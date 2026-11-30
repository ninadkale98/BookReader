# Accounts — silent account + Sign in with Apple

**Every install starts on a silent account** (`POST /account/silent` → email + password stored in iCloud Keychain,
synchronizable). One person's iPhone, iPad and Mac therefore already share one account and one library.

**Sign in with Apple links, it doesn't move.** `AppModel.signInWithApple` (Services/AppleAccount.swift):
1. Already linked (the account's identities include `apple`) → done.
2. `linkIdentityWithIdToken` on the current session → the Apple ID is added to this account. Books, words and
   reading places stay where they are. Apple's name (shared only on the first sign-in) is saved as `full_name`.
3. If linking fails (the Apple ID already belongs to another Hello Book account — e.g. a new device of someone who
   linked before), the same ID token signs in on a throwaway in-memory client to learn that account's user id:
   - same user → done;
   - this account has no books of its own → switch to the Apple account (`setSession`);
   - it has books of its own → ask first ("Switch to that account"); its books stay on the device account.
   After a switch the install is marked `hbAppleAccount`: if that session is ever lost the app shows the sign-in
   page instead of silently logging back in to the device's old account ("Use without signing in" goes back to it).

**Visibility** (RLS, unchanged): a book row is readable by its owner or by everyone when `is_public` (the free
library); chapters, scenes, notes, narrations and Storage files follow the book. Uploads are always private.

**First launch** (Views/OnboardingView.swift): five pages — Hello Book · Listen like a film · Ask about anything ·
Words that stay · Your books, everywhere (Sign in with Apple / Not now). Shown once per install (`hbOnboarded`),
existing installs included. The shelf's person button opens the account sheet (Views/AccountViews.swift) any time.
UI tests: `-hbOnboarded YES` skips the pages, `-hbOnboarding` shows them again.

**Set-up (once):**
- Apple Developer → Identifiers → App ID `com.ninadkale.hellobook` → enable *Sign in with Apple*
  (native only: no Services ID, no key).
- Supabase → Authentication → Sign In / Providers → Apple → enable; *Client IDs* = `com.ninadkale.hellobook`;
  no secret key needed for native sign-in. Authentication → enable *manual linking* (needed for
  `linkIdentityWithIdToken`).

**Before an App Store release:** in-app account deletion (App Review 5.1.1(v)) — delete the user and their files,
and revoke the Apple token (needs a Sign in with Apple key, .p8). Not needed for TestFlight.
