# Orbit Phone 0.6.1 repair

The Android update adds Forwarding → Message format with the existing sender header,
original text only, or experimental digit spacing. The existing format remains the default.
No stored SMS is resent, no notification channel changes, and no Orbit forwarding is enabled.
Digit spacing changes how numbers are copied: remove the spaces when reading a code.
Carrier filtering is outside the app's control; neither alternative guarantees delivery.
No live Vodafone/ISP SMS test has been performed for this release.

## Deploy later without the phone

Download `orbit-phone-repair.py` from the Orbit Phone 0.6.1 release. On Ubuntu, as the
normal account running Orbit services (without sudo):

```sh
python3 orbit-phone-repair.py --check
python3 orbit-phone-repair.py --apply
```

The single file needs only Python's standard library. It checks the exact reviewed backend
and public service-worker versions before changing anything, runs eight isolated receipt
tests, makes source and SQLite backups, applies additive receipt storage, and reloads only
the alert monitor, alert delivery worker and existing school-api process. It does not use ADB,
reboot/control the phone, change pairing keys, change forwarding preferences, or send test SMS.
If source versions differ, it stops for a refreshed package rather than overwriting new work.
It also stops if the owner account cannot find systemctl or PM2.

The deployer prints its backup directory and rollback command. Automatic rollback restores
source if a service reload fails. Rollback refuses to overwrite later edits, and preserves
live message history instead of replacing the database with an old snapshot.

After applying, open Orbit on the iPhone once so the notification worker updates. Install the
separate signed Orbit Phone 0.6.1 APK on Samsung for SMS format choices; the backend deployer
does not install it. A USB connection is unnecessary for these manual download/install steps.

## Duplicate protection

The original worker used a notification tag but did not persist shown-event receipts.
This is a replay risk, not proof of the specific duplicate screenshot's cause; live incident,
push and subscription records could not be inspected while Ubuntu was disconnected.

- The backend stores a durable receipt for each incident/phase and hashed push endpoint.
  Duplicate subscription entries or a restart after acceptance do not resend accepted pushes.
- A network timeout can mean the push was accepted even when the response was lost. It is
  recorded as unconfirmed and is not automatically replayed. Recovery still requires evidence
  that the incident error was sent. This reduces duplicates at the cost of not retrying an
  ambiguous delivery; history does not falsely call it delivered.
- The notification worker stores receipt IDs and times in IndexedDB before displaying a push.
  It suppresses repeated event/incident-phase messages across worker restarts, uses a stable
  notification tag, and ignores expired pushes. It stores no message text in this receipt DB.
- Existing cooldowns, incident routing, SMS forwarding deduplication and spending limits remain.

`patch_notification_repair.py` contains the readable guarded broker changes;
`phone_push_delivery.py` contains the durable sender wrapper; `notification_worker/sw.js`
contains the worker. `repair_deployer_template.py` is the readable deployer; the standalone
`orbit_phone_repair.py` embeds only these repair components, tests and source hashes, not
owner-specific broker source or credentials.

## Validation

Backend discovery with the external broker fixture runs 73 tests. Packaging/deployment was
also tested against temporary files, including drift refusal, idempotence, failed reload and
rollback. Eight browser checks use real IndexedDB in isolated headless Chrome. Eight Java
format checks use synthetic digits; the existing ten forwarding-policy checks still pass.
The APK compiles and verifies against the existing owner signing certificate. The new APK
has not been installed or visually tested on the in-use phone, and the repair has not been
applied to live Ubuntu during this preparation.
