# LinkVault AI (iOS)

Paste any public link and download it: videos, photos, IPA, APK, PDF, ZIP, MP3 and more.
If the link is a public web page, LinkVault scans it (Open Graph / Twitter cards, video, source, img tags,
file links and media URLs in the page code) and lets you download one item or all of them.

Includes a free on-device AI assistant (Apple Vision + NaturalLanguage, no API key, works offline):
OCR text extraction, image/video auto-tagging, summaries, keywords, language detection, link safety check,
short-form hooks/captions/hashtags and library organizing. An optional OpenAI-compatible endpoint can be
added in AI Settings, but it is off by default.

- Save photos/videos to the Photos app
- Share or export any file via the Share Sheet / Files app (Files > On My iPhone > LinkVault AI > Downloads)
- iOS 16+

Not supported on purpose: DRM-protected streams, paywalls, private/sign-in-only content.

## Build

GitHub Actions (macos-15) builds an unsigned IPA on every push to main.
Download the LinkVaultAI-unsigned-ipa artifact from the latest run, then sign it with your own
Apple certificate (Sideloadly, ESign, etc.) and install.
