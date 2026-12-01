# Orbit Phone 0.7.0: SMS to WhatsApp

Forwarding → Forwarding delivery offers SMS or WhatsApp. Choosing WhatsApp requires a
paired phone, asks for confirmation that SMS text (including codes) will travel through
the owner server, and starts monitoring. Only new incoming messages are forwarded;
existing SMS is not replayed. Phone-system notification delivery remains separate.

The owner explicitly approved the existing recipient ending 8486, including OTP/security
codes, before deployment and activation. The adapter requires `expectedRecipient` to match
its fixed configured owner before sending. Callers cannot choose another recipient. The
gateway sends text directly through its WhatsApp socket; it does not submit SMS to a model.

## Handoff

The Android receiver retains the existing original-content deduplication. WhatsApp forwards
use a bounded eight-message outbox encrypted with an Android Keystore AES-GCM key. One
message is uploaded per authenticated existing companion poll, capped at 6,000 UTF-8 bytes.
The new poll fields are `forwards` and `forward_active`; the response adds metadata-only
`forward_results`. Existing clients remain compatible. The authenticated request cap is
48 KB to accommodate JSON escaping and acknowledgements.

The backend uses `whatsapp_forwarding.py` to store a maximum of 50 pending encrypted
messages. Fernet encryption derives its key from the existing private companion pairing
key. The existing delivery worker claims a message before calling the authenticated local
adapter `/forward-sms` route. Its durable ledger is namespaced by forwarding ID and prevents
duplicate sends. Explicit gateway-unavailable responses retry after 15 seconds. An uncertain
send is not automatically replayed. Pending messages expire after ten minutes. Terminal
payloads are erased; only result metadata remains. Stopping/pausing forwarding cancels
unclaimed server work after the next poll. In-flight sends cannot be recalled.

There is no automatic SMS or Orbit fallback for WhatsApp forwards. SMS format and SMS
part limits apply only when SMS delivery is selected. WhatsApp pause/session controls still
apply. Settings backup includes the delivery choice but excludes outbox contents and history.
Monitoring and internet connectivity are required. Accepted means the gateway accepted the
send; it is not a read receipt. Oversized messages fail visibly instead of being truncated.

## Existing owner-host integration

`patch_whatsapp_forwarding.py` provides guarded transformations for the separately deployed
broker and adapter. Install the module beside the broker, apply the transformations to
reviewed copies, and call broker `init()` for additive tables. Back up source and SQLite
first. Rebuild/restart only the existing WhatsApp adapter service with its current compose
file set and persistent state volume, then reload the existing alert/API processes. Keep
pairing keys, sessions, recipient configuration, and existing endpoints unchanged. Do not
commit owner-specific broker code, session state or keys.

The adapter allows a bounded 40 KB JSON envelope for forwarded SMS while keeping the old
300-character notification route limit. This accommodates escaped Arabic text without
silently truncating it. Owner binding and authentication apply before any WhatsApp send.

## Validation

Backend discovery passed 87 tests, including twelve queue/encryption/expiry/cancellation
cases. Eighteen current-broker routing regression cases also passed against the patched
owner-host source using temporary databases and mocked delivery. The existing gateway
regression and new forwarding test passed using synthetic text and a mocked socket,
including long escaped Arabic text, recipient mismatch, authentication, duplicates and
unknown results. Android Java/DEX compilation and existing owner signature verification
passed. The update was installed in place on Samsung and WhatsApp selected in its UI.
The owner confirmed both the WhatsApp connection check and a new Vodafone/ISP message
arrived. Live checks showed accepted forwarding records, no retained terminal payloads,
healthy check-ins, and system alerts still on Orbit.
