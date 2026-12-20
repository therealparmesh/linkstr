package main

import (
	"context"
	"database/sql"
	"log"
	"time"

	_ "modernc.org/sqlite"
)

const (
	pushDedupeTTL  = 30 * 24 * time.Hour
	deviceLifetime = 90 * 24 * time.Hour
	schema         = `
		CREATE TABLE IF NOT EXISTS devices (
			pubkey TEXT NOT NULL,
			device_token TEXT NOT NULL,
			apns_environment TEXT NOT NULL,
			updated_at INTEGER NOT NULL,
			PRIMARY KEY (pubkey, device_token)
		);
		CREATE INDEX IF NOT EXISTS devices_device_token_idx ON devices (device_token);

		CREATE TABLE IF NOT EXISTS archived_conversations (
			pubkey TEXT NOT NULL,
			conversation_id TEXT NOT NULL,
			updated_at INTEGER NOT NULL,
			PRIMARY KEY (pubkey, conversation_id)
		);
		DELETE FROM archived_conversations
		WHERE NOT EXISTS (
			SELECT 1 FROM devices WHERE devices.pubkey = archived_conversations.pubkey
		);
		CREATE TRIGGER IF NOT EXISTS delete_orphaned_archives
		AFTER DELETE ON devices
		WHEN NOT EXISTS (SELECT 1 FROM devices WHERE pubkey = OLD.pubkey)
		BEGIN
			DELETE FROM archived_conversations WHERE pubkey = OLD.pubkey;
		END;

		CREATE TABLE IF NOT EXISTS push_dedupe (
			event_id TEXT NOT NULL,
			notification_type TEXT NOT NULL,
			recipient_pubkey TEXT NOT NULL,
			created_at INTEGER NOT NULL,
			PRIMARY KEY (event_id, notification_type, recipient_pubkey)
		);
		CREATE INDEX IF NOT EXISTS push_dedupe_created_at_idx ON push_dedupe (created_at);

		CREATE TABLE IF NOT EXISTS push_jobs (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			recipient_pubkey TEXT NOT NULL,
			device_token TEXT NOT NULL,
			conversation_id TEXT NOT NULL,
			payload TEXT NOT NULL,
			expires_at INTEGER NOT NULL,
			next_attempt_at INTEGER NOT NULL,
			attempts INTEGER NOT NULL DEFAULT 0
		);
		CREATE INDEX IF NOT EXISTS push_jobs_due_idx ON push_jobs (next_attempt_at);
		CREATE INDEX IF NOT EXISTS push_jobs_expiry_idx ON push_jobs (expires_at);
		CREATE INDEX IF NOT EXISTS push_jobs_recipient_idx ON push_jobs (recipient_pubkey, device_token);
		CREATE TRIGGER IF NOT EXISTS delete_pending_device_pushes
		AFTER DELETE ON devices
		BEGIN
			DELETE FROM push_jobs WHERE recipient_pubkey = OLD.pubkey AND device_token = OLD.device_token;
		END;
		CREATE TRIGGER IF NOT EXISTS cancel_archived_pushes
		AFTER INSERT ON archived_conversations
		BEGIN
			DELETE FROM push_jobs WHERE recipient_pubkey = NEW.pubkey AND conversation_id = NEW.conversation_id;
		END;

		CREATE TABLE IF NOT EXISTS auth_nonces (
			pubkey TEXT NOT NULL,
			nonce TEXT NOT NULL,
			created_at INTEGER NOT NULL,
			PRIMARY KEY (pubkey, nonce)
		);
		CREATE INDEX IF NOT EXISTS auth_nonces_created_at_idx ON auth_nonces (created_at);
	`
)

type store struct {
	db *sql.DB
}

type registeredDevice struct {
	DeviceToken     string
	APNSEnvironment string
}

func newStore(db *sql.DB) (*store, error) {
	if _, err := db.Exec(schema); err != nil {
		return nil, err
	}
	if _, err := db.Exec(
		`DELETE FROM push_dedupe WHERE created_at < ?`,
		time.Now().Add(-pushDedupeTTL).Unix(),
	); err != nil {
		return nil, err
	}
	// Older servers recorded seconds. Start their lease at upgrade to avoid
	// expiring existing installations before they have a chance to check in.
	now := time.Now()
	if _, err := db.Exec("UPDATE devices SET updated_at = ? WHERE updated_at <= ?", now.UnixNano(), now.Unix()); err != nil {
		return nil, err
	}
	return &store{db: db}, nil
}

func (s *store) upsertDevice(ctx context.Context, pubkey, deviceToken, apnsEnvironment string) error {
	return s.write(ctx, func(ctx context.Context, tx *sql.Tx) error {
		if _, err := tx.ExecContext(
			ctx,
			`DELETE FROM devices WHERE device_token = ? AND pubkey <> ?`,
			deviceToken,
			pubkey,
		); err != nil {
			return err
		}
		_, err := tx.ExecContext(
			ctx,
			`INSERT INTO devices (pubkey, device_token, apns_environment, updated_at)
			 VALUES (?, ?, ?, ?)
			 ON CONFLICT(pubkey, device_token) DO UPDATE SET
			   apns_environment = excluded.apns_environment,
			   updated_at = MAX(devices.updated_at + 1, excluded.updated_at)`,
			pubkey,
			deviceToken,
			apnsEnvironment,
			time.Now().UnixNano(),
		)
		return err
	})
}

func (s *store) expireDevices(ctx context.Context, now time.Time) error {
	ctx, cancel := withTimeout(ctx)
	defer cancel()
	_, err := s.db.ExecContext(ctx, "DELETE FROM devices WHERE updated_at < ?", now.Add(-deviceLifetime).UnixNano())
	return err
}

func (s *store) deleteDevice(ctx context.Context, pubkey, deviceToken string) error {
	ctx, cancel := withTimeout(ctx)
	defer cancel()
	_, err := s.db.ExecContext(
		ctx,
		`DELETE FROM devices WHERE pubkey = ? AND device_token = ?`,
		pubkey,
		deviceToken,
	)
	return err
}

func (s *store) replaceArchivedConversations(ctx context.Context, pubkey string, archivedIDs, knownIDs []string) error {
	return s.write(ctx, func(ctx context.Context, tx *sql.Tx) error {
		var hasDevice bool
		if err := tx.QueryRowContext(
			ctx,
			`SELECT EXISTS(SELECT 1 FROM devices WHERE pubkey = ?)`,
			pubkey,
		).Scan(&hasDevice); err != nil {
			return err
		}
		if !hasDevice {
			return nil
		}
		// A missing scope preserves full-list updates from older apps; an empty scope changes nothing.
		if knownIDs == nil {
			if _, err := tx.ExecContext(ctx, `DELETE FROM archived_conversations WHERE pubkey = ?`, pubkey); err != nil {
				return err
			}
		} else {
			for _, id := range knownIDs {
				if _, err := tx.ExecContext(ctx, `DELETE FROM archived_conversations WHERE pubkey = ? AND conversation_id = ?`, pubkey, id); err != nil {
					return err
				}
			}
		}
		now := time.Now().Unix()
		for _, id := range archivedIDs {
			if _, err := tx.ExecContext(
				ctx,
				`INSERT INTO archived_conversations (pubkey, conversation_id, updated_at) VALUES (?, ?, ?)`,
				pubkey,
				id,
				now,
			); err != nil {
				return err
			}
		}
		return nil
	})
}

func (s *store) claimAuthNonce(ctx context.Context, pubkey, nonce string, now time.Time) (bool, error) {
	var inserted bool
	err := s.write(ctx, func(ctx context.Context, tx *sql.Tx) error {
		if _, err := tx.ExecContext(
			ctx,
			`DELETE FROM auth_nonces WHERE created_at < ?`,
			// Future-dated signatures can remain valid for two auth windows.
			now.Add(-2*authTTL).Unix(),
		); err != nil {
			return err
		}

		result, err := tx.ExecContext(
			ctx,
			`INSERT OR IGNORE INTO auth_nonces (pubkey, nonce, created_at) VALUES (?, ?, ?)`,
			pubkey,
			nonce,
			now.Unix(),
		)
		if err != nil {
			return err
		}
		rowsAffected, err := result.RowsAffected()
		inserted = rowsAffected == 1
		return err
	})
	return inserted, err
}

func (s *store) write(ctx context.Context, fn func(context.Context, *sql.Tx) error) error {
	ctx, cancel := withTimeout(ctx)
	defer cancel()

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer func() {
		if err := tx.Rollback(); err != nil && err != sql.ErrTxDone {
			log.Printf("roll back database write: %v", err)
		}
	}()
	if err := fn(ctx, tx); err != nil {
		return err
	}
	return tx.Commit()
}

func withTimeout(parent context.Context) (context.Context, context.CancelFunc) {
	return context.WithTimeout(parent, 15*time.Second)
}
