package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"

	nostr "github.com/nbd-wtf/go-nostr"
	apns2 "github.com/sideshow/apns2"
)

type sentPush struct {
	device registeredDevice
	push   outboundPush
}

type capturingSender struct {
	sent       []sentPush
	sendErr    error
	failDevice string
}

func (s *capturingSender) send(_ context.Context, device registeredDevice, push outboundPush) error {
	s.sent = append(s.sent, sentPush{device: device, push: push})
	if s.failDevice == "" || s.failDevice == device.DeviceToken {
		return s.sendErr
	}
	return nil
}

func TestRegisteredDevicesReceivePushesOnlyFromOtherAccounts(t *testing.T) {
	handler, sender := newTestMux(t)
	senderSecret, senderPubkey := testIdentity(t)
	recipientSecret, recipientPubkey := testIdentity(t)
	registerTestDevice(t, handler, recipientSecret, "device-token-1", "sandbox")
	registerTestDevice(t, handler, senderSecret, "sender-device-token", "sandbox")

	recorder := performSignedJSONRequest(
		t,
		handler,
		"POST",
		"/v1/push",
		pushRequest{
			NotificationType: notificationTypeNewPost,
			EventID:          "event-1",
			ConversationID:   "conversation-1",
			RecipientPubkeys: []string{senderPubkey, recipientPubkey},
		},
		senderSecret,
		http.StatusAccepted,
	)
	var response struct {
		Status           string `json:"status"`
		RecipientCount   int    `json:"recipient_count"`
		CandidateDevices int    `json:"candidate_devices"`
	}
	if err := json.Unmarshal(recorder.Body.Bytes(), &response); err != nil {
		t.Fatalf("decode response body: %v", err)
	}

	if response.Status != "accepted" || response.RecipientCount != 1 || response.CandidateDevices != 1 {
		t.Fatalf("unexpected push response: %#v", response)
	}
	if len(sender.sent) != 1 || sender.sent[0].device.DeviceToken != "device-token-1" {
		t.Fatalf("unexpected sends: %#v", sender.sent)
	}
	if sender.sent[0].push.NotificationType != notificationTypeNewPost {
		t.Fatalf("unexpected push: %#v", sender.sent[0].push)
	}

	sendTestPush(t, handler, senderSecret, senderPubkey, "self-only-event")
	if len(sender.sent) != 1 {
		t.Fatalf("self-only recipients must not produce another push: %#v", sender.sent)
	}
}

func TestScopedArchiveStatePreservesUnknownSessions(t *testing.T) {
	handler, sender := newTestMux(t)
	senderSecret, _ := testIdentity(t)
	recipientSecret, recipientPubkey := testIdentity(t)
	registerTestDevice(t, handler, recipientSecret, "device-token", "sandbox")
	for range 2 {
		performSignedJSONRequest(t, handler, "PUT", "/v1/conversations/archive-state",
			archiveStateRequest{[]string{"conversation-1"}, []string{"conversation-1"}}, recipientSecret, http.StatusAccepted)
	}
	for _, state := range []archiveStateRequest{
		{[]string{}, []string{}},
		{[]string{"unrelated"}, []string{"unrelated"}},
		{[]string{}, []string{"unrelated"}},
	} {
		performSignedJSONRequest(t, handler, "PUT", "/v1/conversations/archive-state",
			state, recipientSecret, http.StatusAccepted)
	}
	registerTestDevice(t, handler, senderSecret, "sender-token", "sandbox")
	performSignedJSONRequest(t, handler, "PUT", "/v1/conversations/archive-state",
		archiveStateRequest{[]string{}, []string{"conversation-1"}}, senderSecret, http.StatusAccepted)
	sendTestPush(t, handler, senderSecret, recipientPubkey, "still-archived")
	if len(sender.sent) != 0 {
		t.Fatal("an empty, unrelated, or other account's update cleared an archive choice")
	}
	performSignedJSONRequest(t, handler, "PUT", "/v1/conversations/archive-state",
		archiveStateRequest{[]string{}, []string{"conversation-1"}}, recipientSecret, http.StatusAccepted)
	sendTestPush(t, handler, senderSecret, recipientPubkey, "unarchived")
	if len(sender.sent) != 1 {
		t.Fatal("explicit unarchive did not restore notifications")
	}
}

func TestUnscopedArchiveStateReplacesTheFullList(t *testing.T) {
	handler, sender := newTestMux(t)
	senderSecret, _ := testIdentity(t)
	recipientSecret, recipientPubkey := testIdentity(t)
	registerTestDevice(t, handler, recipientSecret, "device-token", "sandbox")
	performSignedJSONRequest(t, handler, "PUT", "/v1/conversations/archive-state",
		archiveStateRequest{[]string{"unrelated"}, []string{"unrelated"}}, recipientSecret, http.StatusAccepted)
	performSignedJSONRequest(t, handler, "PUT", "/v1/conversations/archive-state",
		map[string]any{"archived_conversation_ids": []string{"conversation-1"}}, recipientSecret, http.StatusAccepted)
	sendTestPush(t, handler, senderSecret, recipientPubkey, "archived")
	if len(sender.sent) != 0 {
		t.Fatal("archive did not suppress notifications")
	}
	performSignedJSONRequest(t, handler, "POST", "/v1/push", pushRequest{
		NotificationType: notificationTypeNewPost, EventID: "unrelated-post",
		ConversationID: "unrelated", RecipientPubkeys: []string{recipientPubkey},
	}, senderSecret, http.StatusAccepted)
	if len(sender.sent) != 1 {
		t.Fatal("unscoped update did not replace the account's archive state")
	}
	performSignedJSONRequest(t, handler, "PUT", "/v1/conversations/archive-state",
		archiveStateRequest{ArchivedConversationIDs: []string{}}, recipientSecret, http.StatusAccepted)
	sendTestPush(t, handler, senderSecret, recipientPubkey, "unarchived")
	if len(sender.sent) != 2 {
		t.Fatal("unarchive did not restore notifications")
	}
}

func TestInvalidArchiveStateCannotClearSavedChoices(t *testing.T) {
	handler, sender := newTestMux(t)
	senderSecret, _ := testIdentity(t)
	recipientSecret, recipientPubkey := testIdentity(t)
	registerTestDevice(t, handler, recipientSecret, "device-token", "sandbox")
	performSignedJSONRequest(t, handler, "PUT", "/v1/conversations/archive-state",
		archiveStateRequest{[]string{"conversation-1"}, []string{"conversation-1"}}, recipientSecret, http.StatusAccepted)
	invalid := []any{
		map[string]any{},
		map[string]any{"archived_conversation_ids": nil},
		map[string]any{"archived_conversation_ids": []any{nil}},
		archiveStateRequest{ArchivedConversationIDs: []string{" padded "}},
		map[string]any{"archived_conversation_ids": "conversation-1"},
		map[string]any{"archived_conversation_ids": []string{}, "known_conversation_ids": false},
		archiveStateRequest{[]string{}, []string{"conversation-1", ""}},
		archiveStateRequest{[]string{}, []string{"conversation-1", " padded "}},
		archiveStateRequest{[]string{""}, []string{"conversation-1"}},
		archiveStateRequest{[]string{"unrelated"}, []string{"conversation-1"}},
	}
	for _, body := range invalid {
		performSignedJSONRequest(t, handler, "PUT", "/v1/conversations/archive-state",
			body, recipientSecret, http.StatusBadRequest)
	}
	sendTestPush(t, handler, senderSecret, recipientPubkey, "still-archived")
	if len(sender.sent) != 0 {
		t.Fatal("a malformed update cleared an archive choice")
	}
}

func TestPushDedupeSuppressesRepeatDelivery(t *testing.T) {
	handler, sender := newTestMux(t)
	senderSecret, _ := testIdentity(t)
	recipientSecret, recipientPubkey := testIdentity(t)
	registerTestDevice(t, handler, recipientSecret, "device-token-1", "sandbox")

	request := pushRequest{
		NotificationType: notificationTypeNewEmojiReaction,
		EventID:          "event-1",
		ConversationID:   "conversation-1",
		RecipientPubkeys: []string{recipientPubkey},
		Emoji:            "🔥",
		PostID:           "root-post",
	}
	for range 2 {
		performSignedJSONRequest(t, handler, "POST", "/v1/push", request, senderSecret, http.StatusAccepted)
	}

	if len(sender.sent) != 1 {
		t.Fatalf("expected dedupe to keep a single send, got %d", len(sender.sent))
	}
	encoded, err := buildPayload(sender.sent[0].push).MarshalJSON()
	if err != nil {
		t.Fatal(err)
	}
	var payload map[string]any
	if err := json.Unmarshal(encoded, &payload); err != nil {
		t.Fatal(err)
	}
	if payload["post_id"] != "root-post" || payload["event_id"] != "event-1" || payload["conversation_id"] != "conversation-1" {
		t.Fatalf("reaction navigation IDs were lost: %#v", payload)
	}
}

func TestPermanentAPNSErrorRemovesDevice(t *testing.T) {
	handler, sender := newTestMux(t)
	sender.sendErr = permanentDeviceError("apns rejection: Unregistered")
	senderSecret, _ := testIdentity(t)
	recipientSecret, recipientPubkey := testIdentity(t)
	registerTestDevice(t, handler, recipientSecret, "invalid-device-token", "production")

	for _, eventID := range []string{"event-1", "event-2"} {
		sendTestPush(t, handler, senderSecret, recipientPubkey, eventID)
	}
	if len(sender.sent) != 1 {
		t.Fatalf("expected invalid token to be removed after one send, got %d attempts", len(sender.sent))
	}
}

func TestExpiredAPNSTokenDeletesDeviceWithoutRetry(t *testing.T) {
	var attempts atomic.Int32
	apnsServer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		attempts.Add(1)
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusGone)
		_, _ = w.Write([]byte(`{"reason":"ExpiredToken"}`))
	}))
	defer apnsServer.Close()

	store, db := newTestStore(t)
	client := &apns2.Client{Host: apnsServer.URL, HTTPClient: apnsServer.Client()}
	server := &apiServer{
		store:  store,
		sender: &apnsSender{topic: "com.parmscript.linkstr", sandbox: client, production: client},
	}
	handler := newHTTPHandler(server)
	senderSecret, _ := testIdentity(t)
	recipientSecret, recipientPubkey := testIdentity(t)
	registerTestDevice(t, handler, recipientSecret, "expired-device-token", "production")

	sendTestPush(t, handler, senderSecret, recipientPubkey, "event-1")
	drainTestPushes(t, server, time.Now())
	assertPendingPushes(t, store, 0)

	var remainingDevices int
	if err := db.QueryRow(`SELECT COUNT(*) FROM devices WHERE device_token = ?`, "expired-device-token").Scan(&remainingDevices); err != nil {
		t.Fatal(err)
	}
	if remainingDevices != 0 {
		t.Fatalf("expected expired device token to be deleted, got %d remaining", remainingDevices)
	}
	if got := attempts.Load(); got != 1 {
		t.Fatalf("expected 1 APNs attempt without retry, got %d", got)
	}
}

func TestAuthNonceStorageFailureReturnsInternalServerError(t *testing.T) {
	store, db := newTestStore(t)
	handler := newHTTPHandler(&apiServer{store: store, sender: &capturingSender{}})
	if _, err := db.Exec(`CREATE TRIGGER simulate_nonce_failure BEFORE INSERT ON auth_nonces
		BEGIN SELECT RAISE(ABORT, 'disk failure'); END;`); err != nil {
		t.Fatal(err)
	}
	secret, _ := testIdentity(t)
	performSignedJSONRequest(
		t,
		handler,
		"POST",
		"/v1/devices/register",
		registerDeviceRequest{DeviceToken: "device-token-1", APNSEnvironment: "sandbox"},
		secret,
		http.StatusInternalServerError,
	)
}

func TestUnregisterDeviceRemovesPushTarget(t *testing.T) {
	handler, sender := newTestMux(t)
	senderSecret, _ := testIdentity(t)
	recipientSecret, recipientPubkey := testIdentity(t)
	registerTestDevice(t, handler, recipientSecret, "device-token-1", "sandbox")
	performSignedJSONRequest(
		t,
		handler,
		"POST",
		"/v1/devices/unregister",
		unregisterDeviceRequest{DeviceToken: "device-token-1"},
		recipientSecret,
		http.StatusAccepted,
	)
	sendTestPush(t, handler, senderSecret, recipientPubkey, "event-1")

	if len(sender.sent) != 0 {
		t.Fatalf("expected no sends after unregister, got %d", len(sender.sent))
	}
}

func TestMissingAuthorizationIsRejected(t *testing.T) {
	handler, _ := newTestMux(t)
	body, err := json.Marshal(registerDeviceRequest{
		DeviceToken:     "device-token-1",
		APNSEnvironment: "sandbox",
	})
	if err != nil {
		t.Fatalf("marshal request body: %v", err)
	}

	recorder := httptest.NewRecorder()
	handler.ServeHTTP(recorder, httptest.NewRequest("POST", "/v1/devices/register", bytes.NewReader(body)))
	if recorder.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401, got %d body=%s", recorder.Code, recorder.Body.String())
	}
}

func TestAuthorizationNonceReplayIsRejected(t *testing.T) {
	handler, _ := newTestMux(t)
	secret, _ := testIdentity(t)
	body, err := json.Marshal(registerDeviceRequest{
		DeviceToken:     "device-token-1",
		APNSEnvironment: "sandbox",
	})
	if err != nil {
		t.Fatalf("marshal request body: %v", err)
	}

	firstRequest, err := signedJSONRequest("POST", "/v1/devices/register", body, secret)
	if err != nil {
		t.Fatalf("build signed request: %v", err)
	}
	firstRecorder := httptest.NewRecorder()
	handler.ServeHTTP(firstRecorder, firstRequest)
	if firstRecorder.Code != http.StatusAccepted {
		t.Fatalf("expected first request to succeed, got %d body=%s", firstRecorder.Code, firstRecorder.Body.String())
	}

	secondRequest := httptest.NewRequest("POST", "/v1/devices/register", bytes.NewReader(body))
	secondRequest.Header.Set("Authorization", firstRequest.Header.Get("Authorization"))
	secondRecorder := httptest.NewRecorder()
	handler.ServeHTTP(secondRecorder, secondRequest)
	if secondRecorder.Code != http.StatusUnauthorized {
		t.Fatalf("expected replay to be rejected, got %d body=%s", secondRecorder.Code, secondRecorder.Body.String())
	}
}

func TestRequestBodySizeLimit(t *testing.T) {
	handler, _ := newTestMux(t)
	secret, _ := testIdentity(t)
	payload, err := json.Marshal(registerDeviceRequest{
		DeviceToken: "device-token", APNSEnvironment: "sandbox",
	})
	if err != nil {
		t.Fatal(err)
	}

	for _, testCase := range []struct {
		name   string
		size   int
		status int
	}{
		{"at limit", maxRequestBodyBytes, http.StatusAccepted},
		{"over limit", maxRequestBodyBytes + 1, http.StatusBadRequest},
	} {
		t.Run(testCase.name, func(t *testing.T) {
			body := append(payload, bytes.Repeat([]byte(" "), testCase.size-len(payload))...)
			request, err := signedJSONRequest("POST", "/v1/devices/register", body, secret)
			if err != nil {
				t.Fatalf("build signed request: %v", err)
			}
			recorder := httptest.NewRecorder()
			handler.ServeHTTP(recorder, request)
			if recorder.Code != testCase.status {
				t.Fatalf("expected %d, got %d body=%s", testCase.status, recorder.Code, recorder.Body.String())
			}
		})
	}
}

func TestNewPushSenderRequiresAPNSConfigWhenNotDisabled(t *testing.T) {
	if _, err := newPushSender(config{}); err == nil {
		t.Fatal("expected missing APNs config to fail when APNS_DISABLE is not set")
	}
}

func TestNewPushSenderAllowsNoOpWhenDisabled(t *testing.T) {
	sender, err := newPushSender(config{apnsDisable: true})
	if err != nil {
		t.Fatalf("expected APNS_DISABLE to allow no-op sender: %v", err)
	}
	if _, ok := sender.(noOpSender); !ok {
		t.Fatalf("expected noOpSender, got %T", sender)
	}
}

func newTestMux(t *testing.T) (http.Handler, *capturingSender) {
	t.Helper()
	store, _ := newTestStore(t)
	sender := &capturingSender{}
	server := &apiServer{store: store, sender: sender}
	handler := newHTTPHandler(server)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		handler.ServeHTTP(w, r)
		drainTestPushes(t, server, time.Now())
	}), sender
}

func testIdentity(t *testing.T) (string, string) {
	t.Helper()
	secret := nostr.GeneratePrivateKey()
	pubkey, err := nostr.GetPublicKey(secret)
	if err != nil {
		t.Fatalf("get public key: %v", err)
	}
	return secret, pubkey
}

func registerTestDevice(t *testing.T, handler http.Handler, secret, deviceToken, environment string) {
	t.Helper()
	performSignedJSONRequest(
		t,
		handler,
		"POST",
		"/v1/devices/register",
		registerDeviceRequest{DeviceToken: deviceToken, APNSEnvironment: environment},
		secret,
		http.StatusAccepted,
	)
}

func sendTestPush(t *testing.T, handler http.Handler, secret, recipientPubkey, eventID string) {
	t.Helper()
	performSignedJSONRequest(
		t,
		handler,
		"POST",
		"/v1/push",
		pushRequest{
			NotificationType: notificationTypeNewPost,
			EventID:          eventID,
			ConversationID:   "conversation-1",
			RecipientPubkeys: []string{recipientPubkey},
		},
		secret,
		http.StatusAccepted,
	)
}

func performSignedJSONRequest(
	t *testing.T,
	handler http.Handler,
	method, path string,
	body any,
	secret string,
	expectedStatus int,
) *httptest.ResponseRecorder {
	t.Helper()
	requestBody, err := json.Marshal(body)
	if err != nil {
		t.Fatalf("marshal request body: %v", err)
	}
	request, err := signedJSONRequest(method, path, requestBody, secret)
	if err != nil {
		t.Fatalf("build signed request: %v", err)
	}
	recorder := httptest.NewRecorder()
	handler.ServeHTTP(recorder, request)
	if recorder.Code != expectedStatus {
		t.Fatalf("unexpected status %d body=%s", recorder.Code, recorder.Body.String())
	}
	return recorder
}

func signedJSONRequest(method, path string, body []byte, secret string) (*http.Request, error) {
	bodyHash := sha256.Sum256(body)
	event := nostr.Event{
		CreatedAt: nostr.Now(),
		Kind:      nostr.KindHTTPAuth,
		Tags: nostr.Tags{
			{"method", method},
			{"path", path},
			{"payload_sha256", hex.EncodeToString(bodyHash[:])},
			{"nonce", nostr.GeneratePrivateKey()},
		},
		Content: "",
	}
	if err := event.Sign(secret); err != nil {
		return nil, err
	}
	authPayload, err := json.Marshal(event)
	if err != nil {
		return nil, err
	}
	request := httptest.NewRequest(method, path, bytes.NewReader(body))
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set("Authorization", "Nostr "+base64.StdEncoding.EncodeToString(authPayload))
	return request, nil
}
