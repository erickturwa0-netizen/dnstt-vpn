# ETUZA Tunnel Plus platform code signing

Never commit a private key, password, PFX, JKS, or GPG secret key to the repository. Store private material only in GitHub Actions repository secrets and keep an offline backup.

## Android

Android release signing is already configured. The Android workflow requires these existing repository secrets:

- ETUZA_KEYSTORE_BASE64
- ETUZA_KEYSTORE_PASSWORD
- ETUZA_KEY_ALIAS
- ETUZA_KEY_PASSWORD

The release build uses the stable JKS keystore. The workflow now verifies the resulting APK signature and publishes a signing-certificate report. **Do not replace this keystore**: Android will reject in-place updates signed with a different key.

The v665 Android workflow run completed its stable-signing-key setup successfully.

## Windows (x86, x64, ARM64)

The Windows workflow signs each NSIS installer when both secrets below exist:

- ETUZA_WINDOWS_SIGNING_PFX_BASE64: Base64-encoded PFX file containing the code-signing certificate and private key.
- ETUZA_WINDOWS_SIGNING_PFX_PASSWORD: password protecting that PFX.

A no-cost self-signed code-signing certificate can be created on a trusted Windows computer in PowerShell:

```powershell
$cert = New-SelfSignedCertificate -Subject "CN=ETUZA TUNNEL PLUS" -Type CodeSigningCert -CertStoreLocation "Cert:\CurrentUser\My" -KeyAlgorithm RSA -KeyLength 3072 -HashAlgorithm SHA256 -KeyExportPolicy Exportable -NotAfter (Get-Date).AddYears(5)
$password = Read-Host "Set a strong PFX password" -AsSecureString
Export-PfxCertificate -Cert $cert -FilePath ".\ETUZA-Windows-CodeSigning.pfx" -Password $password
Export-Certificate -Cert $cert -FilePath ".\ETUZA-Windows-CodeSigning.cer"
$bytes = [System.IO.File]::ReadAllBytes(".\ETUZA-Windows-CodeSigning.pfx")
[Convert]::ToBase64String($bytes) | Set-Clipboard
```

Paste the clipboard value into ETUZA_WINDOWS_SIGNING_PFX_BASE64, and enter the same password used for the PFX in ETUZA_WINDOWS_SIGNING_PFX_PASSWORD. Do not upload the PFX to GitHub Releases or commit it.

The workflow verifies the Authenticode signature and publishes only the public .cer certificate with the release. A self-signed certificate is **not** trusted by Windows by default and does not guarantee removal of SmartScreen warnings. Users should verify the certificate thumbprint through an independent trusted channel before importing it.

## Linux (x64 and ARM64 DEB/AppImage)

The release publisher creates detached ASCII-armored GPG signatures for every Linux DEB and AppImage when both secrets exist:

- ETUZA_LINUX_GPG_PRIVATE_KEY: complete ASCII-armored private key export.
- ETUZA_LINUX_GPG_PASSPHRASE: passphrase protecting that private key.

Generate a dedicated release-signing key on a trusted computer using GPG, protect it with a strong passphrase, and export only that key:

```sh
gpg --full-generate-key
gpg --list-secret-keys --keyid-format LONG
gpg --armor --export-secret-keys YOUR_KEY_FINGERPRINT > etuza-linux-signing-private.asc
```

Add the complete contents of etuza-linux-signing-private.asc to ETUZA_LINUX_GPG_PRIVATE_KEY and the key passphrase to ETUZA_LINUX_GPG_PASSPHRASE. Keep the private export and passphrase offline after configuring the secrets. The workflow exports the matching public key and verifies each generated signature before publishing.

Users can verify a downloaded package after importing the included public key:

```sh
gpg --import ETUZA-LINUX-SIGNING-PUBLIC-KEY-vVERSION.asc
gpg --verify ETUZA-TUNNEL-PLUS-vVERSION-linux-x64.deb.asc ETUZA-TUNNEL-PLUS-vVERSION-linux-x64.deb
```

Replace VERSION and the asset names with the release version and architecture being checked.

## macOS and iOS/iPadOS

macOS remains unsigned and not notarized. An ad-hoc signature is not equivalent to a Developer ID signature and notarization, so this pipeline does not label it as trusted distribution.

iOS/iPadOS remains an unsigned developer-test bundle. A normal installable VPN release requires Apple signing, provisioning, and the Network Extension entitlement; free signing does not remove those requirements.

## Add the repository secrets

In the GitHub repository, open **Settings → Secrets and variables → Actions → New repository secret**. Add only the relevant values above. Secret values are masked in Actions logs. Never send private key material or passwords in chat, issues, pull requests, or source files.

Signing a binary proves that it matches the signing identity; it does not by itself prove that its VPN engines have passed device-level runtime tests.
