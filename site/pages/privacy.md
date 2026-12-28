# Glass privacy policy

Glass connects your devices to your own computers. What's on your screen, what you type, your files, your voice and your chats go between your device and your computer, encrypted, and nobody else can read them. That includes the person who makes Glass. There are no ads and no tracking, and nothing is sold or shared for marketing.

Glass is made by Nathan Tarasiuk. It's open source, so [anyone can check this](https://github.com/Ntarasiuk/glass).

## What stays on your devices

- **The screen, sound, keyboard, files, clipboard, terminal and chats** go straight from your computer to your device. When there's no direct way, they pass through a relay run by Cloudflare, still encrypted from end to end.
- **On your iPhone or iPad,** Glass keeps your settings, the computers you've opened, a small picture of each one's screen (for the list and the widget) and your dictation history. You can turn the pictures off in Settings, and deleting the app deletes all of it.
- **Your voice.** Dictation is turned into text on your device. If you turn on the microphone for your computer, the sound goes to that computer only.
- **Face ID, Touch ID and passkeys** are handled by Apple. Glass only learns whether it was you.
- **The camera** is used to scan a code that connects you to a computer. The picture isn't kept.

## What glassdesk.dev keeps

You can use Glass without an account. Each of these only applies if you use it:

- **An account.** A random number, your passkey's public half, and the names and public keys of the computers you add. No name, no email, no password. It's kept until you delete it. An app that's signed in is remembered until it's signed out, or hasn't been used for 90 days.
- **Connecting from anywhere.** glassdesk.dev introduces your device to your computer, which takes both of their network addresses. They aren't stored.
- **Notifications on an iPhone or iPad.** Your computer encrypts them for your device alone, then glassdesk.dev passes them to Apple. Neither can read them, and they aren't stored. One exception, if you ask to hear when a computer goes offline: that one notification waits at glassdesk.dev, encrypted, until it's sent or you turn it off.
- **Fleet.** Only if you turn it on for a computer: the details it reports about itself, until you remove it from your account.
- **Feedback you send:** your message, your email address if you give one, your country, and your version of Glass if the form knows it. It's kept so it can be answered and acted on.
- **Limits against abuse.** Some requests are counted under a scrambled form of your network address, which can't be read back from it. The address itself isn't kept there.

## The website

Visits to the pages of glassdesk.dev are counted without cookies: which pages, clicks, speed and errors, and recordings of some visits with the text masked. Downloads are counted with the country and a scrambled form of the network address. None of this runs in the app, in the viewer (glassdesk.dev/app), or on [your computers](/computers).

## Who else is involved

- **Cloudflare** runs glassdesk.dev and the relay. As with any website, it sees the network address of whoever connects, and keeps logs of requests for a short time.
- **Apple** delivers notifications to iPhones and iPads. In a browser, that's the company behind the browser.
- **Claude and Codex,** if you use them through Glass, run on your own computer with your own account there. What you ask them goes to Anthropic or OpenAI under their terms, not through glassdesk.dev.

## Deleting it

- **Your account:** in the iPhone and iPad app, **Settings › Delete account**, or at [glassdesk.dev/computers](/computers). It goes at once, with everything in it.
- **Anything else,** such as feedback you sent: [ask](/support), and it's deleted.

You can also ask what's kept about you. As accounts have no name or email, you may need to show that one is yours by signing in.

## Children

Glass isn't made for children, and doesn't knowingly keep anything about them.

## Changes

If this changes, the new version is here with its date, and every earlier one is [on GitHub](https://github.com/Ntarasiuk/glass/commits/main/site/pages/privacy.md).

Questions? [Get in touch](/support).
