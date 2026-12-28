# Help with Glass

Glass is made by one person, who reads everything.

- **[Write to me](/features#feedback).** Leave your email address if you'd like an answer.
- **[Report a problem or ask in public](https://github.com/Ntarasiuk/glass/issues)** on GitHub, where others can help too.
- **Found a security problem?** [Report it privately](https://github.com/Ntarasiuk/glass/security/advisories/new), please.

## First steps on an iPhone or iPad

1. **Put Glass on the computer** you want to use. On a Mac or Linux, run `curl -fsSL glassdesk.dev | sh`. [On Windows](/windows).
2. **Open the app.** Computers on the same Wi-Fi or your Tailscale network appear by themselves. For anywhere else, scan the code from `glass link` on the computer, or sign in with a passkey.
3. **Tap the computer.** It may ask someone there to let you in the first time.

## When something doesn't work

- **The computer isn't in the list.** Check that it's awake, and that Glass is running: `glass status` on the computer says so. On the iPhone, **Settings › Apps › Glass › Local Network** has to be on.
- **You can see the screen but not control it.** The Mac needs to allow it: **System Settings › Privacy & Security › Accessibility**, then turn on Glass.
- **The screen is black.** On the Mac, **System Settings › Privacy & Security › Screen & System Audio Recording**, then turn on Glass.
- **Notifications don't arrive.** In the app, open the computer, then **… › Notifications**. Both the computer and the app need an up-to-date Glass.
- **It's slow or blurry.** Being on the same network is fastest. **Sharp text**, under **…**, makes small letters crisp.

There's more in the [documentation](/docs#troubleshooting).

## Your account

Delete it in the app, under **Settings › Delete account**, or at [glassdesk.dev/computers](/computers). What Glass keeps about you is in the [privacy policy](/privacy).
