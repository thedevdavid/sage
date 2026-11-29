# Signing and notarizing the macOS app

The menu bar app currently ships **ad-hoc signed**. macOS blocks it on first
launch with *"Apple could not verify sage.app is free of malware"*, and the only
way past that is the `xattr` command in the cask caveat — after the user has
already been told the app might be malware. Homebrew 6 removed the
`--no-quarantine` flag, so cask users cannot opt out at install time either.

Signing with a Developer ID certificate and notarizing with Apple removes the
warning for everyone, whether they install via `brew install --cask` or download
the zip from the releases page.

`.github/workflows/release.yml` already implements this. It signs and notarizes
when the secrets below exist, and falls back to the ad-hoc build when they
don't — so releases keep working until the setup is finished.

## Setup

### 1. Apple Developer Program membership

Developer ID Application certificates are only issued to paid members ($99/yr):
<https://developer.apple.com/programs>

A free account gets `Apple Development` certificates, which are for local
development only and cannot be notarized.

Note the 10-character Team ID from Membership details.

### 2. Create the certificate

Xcode → Settings → Accounts → select the Apple ID → Manage Certificates → **+**
→ **Developer ID Application**.

The private key lands in your login keychain.

### 3. Export it as .p12

Keychain Access → login → My Certificates → right-click
*Developer ID Application: …* → Export → save as `.p12` and set a password.

### 4. App-specific password for notarytool

<https://appleid.apple.com> → Sign-In and Security → App-Specific Passwords →
generate one labelled `notarytool`.

### 5. Store the secrets

```bash
base64 -i cert.p12 | gh secret set APPLE_CERT_P12 --repo thedevdavid/sage
gh secret set APPLE_CERT_PASSWORD --repo thedevdavid/sage
gh secret set APPLE_ID --repo thedevdavid/sage
gh secret set APPLE_APP_PASSWORD --repo thedevdavid/sage
gh secret set APPLE_TEAM_ID --repo thedevdavid/sage

rm cert.p12   # don't leave the exported private key on disk
```

| Secret | Value |
| --- | --- |
| `APPLE_CERT_P12` | base64 of the exported `.p12` |
| `APPLE_CERT_PASSWORD` | password set during the `.p12` export |
| `APPLE_ID` | Apple ID email |
| `APPLE_APP_PASSWORD` | app-specific password from step 4 |
| `APPLE_TEAM_ID` | 10-character Team ID from step 1 |

## What the workflow does

1. Imports the `.p12` into a throwaway keychain on the runner and finds the
   Developer ID Application identity (fails loudly if the `.p12` has none).
2. Builds with `--timestamp --options=runtime` — hardened runtime is required
   for notarization and is already enabled in the project.
3. Submits `sage.app.zip` to `xcrun notarytool submit --wait`.
4. Staples the ticket into the bundle and re-zips, so the released asset carries
   the ticket and validates offline.
5. Runs `spctl -a -vvv -t install` as a gate. If Gatekeeper rejects the app,
   the release fails instead of shipping a broken build.

Without the secrets it logs a warning, builds ad-hoc, and skips notarization.

## After the first notarized release

Remove the quarantine caveat from `Casks/sage-app.rb` in `thedevdavid/homebrew-tap`
— it's wrong once the app is notarized. Confirm on a machine that has never run
the app that it opens with no warning.

## Verifying by hand

```bash
codesign -dv --verbose=4 /Applications/sage.app   # expect Developer ID, not adhoc
spctl -a -vvv -t install /Applications/sage.app   # expect: source=Notarized Developer ID
xcrun stapler validate /Applications/sage.app     # expect: The validate action worked
```

## Installed packaging layouts

`cli/bin/sage.js` resolves `SKILL.md` across three layouts — keep all three
working when changing CLI paths or packaging:

- **Repo checkout**: `cli/bin/sage.js` → `../skills/sage/SKILL.md`
- **npm package (`@thedevdavid/sage`)**: `bin/sage.js` → `skill/sage/SKILL.md`
  (copied by `.github/workflows/release.yml` before `npm publish`)
- **Homebrew formula (`thedevdavid/homebrew-tap/Formula/sage.rb`)**: installs
  `cli/` into `libexec/` and `skills/sage/SKILL.md` into
  `libexec/skills/sage/SKILL.md` (`bin/sage` wrapper invokes `libexec/bin/sage.js`)

## Rotating `TAP_TOKEN`

`Bump homebrew tap` in `.github/workflows/release.yml` pushes bumped
`Formula/sage.rb` and `Casks/sage-app.rb` to `thedevdavid/homebrew-tap` using a
fine-grained PAT stored as `TAP_TOKEN` (scoped solely to
`thedevdavid/homebrew-tap`, `Contents: Read and write`). Fine-grained PATs
expire periodically; rotate with:

```bash
gh secret set TAP_TOKEN --repo thedevdavid/sage
```
