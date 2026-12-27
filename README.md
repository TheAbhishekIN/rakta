<img src="assets/icon.png" width="96" alt="Rakta's icon, a drop of blood">

# Rakta

**Talk, and Rakta uses your Mac for you.** It looks at your screen, moves a blood-drop cursor, clicks, types and opens
things, with the AI model and API key you choose.

> **This is an experiment in the [Blood](https://blood-lang.org) language.** I wanted to know how far a new language can go
> on a real Mac app: a voice agent with its own interface. Blood is pre-alpha and changes often, and so does Rakta. Expect
> rough edges, and do not use it for anything important.

*Rakta* means blood. Every decision is made in Blood: the agent loop, the safety rules, the providers and the whole
interface. A layer of Objective-C does what Blood cannot reach by itself yet, such as the microphone, the
screen and the mouse.

The idea comes from OpenAI's Skydive. Rakta is a separate project, written from scratch, and uses no Skydive API. It is
not affiliated with OpenAI or with Anomaly, the makers of Blood.

## What works, and what does not yet

- It works from the source code only. There is no ready-made download yet.
- Control works best with the permission for all apps. With only some apps allowed, macOS can drop clicks and keys.
- Only the maker's own Mac has run it so far. Not every provider has been tried with a real key.
- Models make mistakes. Rakta asks before risky steps, but watch it while it works. Pressing Esc twice stops it.

## Build and run

    ./scripts/build.sh              # quick build
    ./scripts/build.sh --release    # optimized build
    open build/Rakta.app

You need macOS 15 or later on Apple silicon, Xcode, and Blood 0.0.25. Other versions of Blood may not build it.

## First start

1. **Permissions**: allow all five. For the first one, turn on “Control your entire Mac and all apps” for Rakta: with only some apps allowed, macOS drops its mouse clicks and keys. If macOS still says no, quit Rakta and open it again.
2. **Model**: choose a provider and add your key. Rakta loads the models your key can use.
3. Hold **Control + Shift + Space**, say what you need, and let go.

## Using it

Rakta is used by voice only. A small bar floats just below the menu bar. Drag it anywhere; it stays there, and it goes
back to its place when you drop it near the top center.

| Do this | To |
|---|---|
| Hold the shortcut | talk, and send when you let go |
| Tap the shortcut | keep listening, so you can just talk; it turns off after a minute of silence |
| Say “stop”, tap the shortcut, press Esc twice, or press the stop button | stop |
| Say “allow it” or “no” | answer when Rakta asks for your OK |
| Move your mouse | pause it; it goes on after you rest |
| Say more while it works | change the plan |
| Say “remember that I use Chrome” | keep a note for later requests; “forget everything” clears them |

Some commands are instant and need no key: “open Safari”, “scroll down a bit”, “next tab”, “type hello”,
“press command S”, “zoom in”, “undo”, “again”, “search YouTube for standup comedy”.

Rakta asks before it sends, deletes, buys or shares something. It never types passwords, never answers macOS permission
questions, and never logs you out. **Settings > Behavior > Show me, don't touch** lets it only explain and draw.

## Providers

OpenAI, Anthropic, Gemini, DeepSeek, Kimi, Muse Ember, OpenRouter, Ollama on this Mac, and any other address that
speaks OpenAI's chat format. To add one, add a line to [src/providers/catalog.blood](src/providers/catalog.blood).

The Muse Ember address is a best guess. If it does not work, choose *Other* and enter the address from Meta's documentation.

## Privacy

- Keys are kept in your Keychain. They go only to the provider they belong to.
- When you ask for something, a picture of your screen and the text of the app in front go to that provider.
- Password fields and the windows of password managers are blacked out in that picture.
- Pictures stay in memory. Rakta writes no pictures, sound or conversations to disk, only your settings and the notes you ask it to remember. Its log in `~/Library/Logs/Rakta` names the app, the kind of each step, the kind and number of items, and whether it worked, but never what you say or type or what a page says.
- Your voice is turned into text on this Mac, unless you allow Apple's online service in Settings.

## Thanks

Some ideas, such as checking that a step really changed the screen, come from studying
[Freefall](https://github.com/walidboulanouar/freefall) (MIT). Rakta's code is its own.

## Finding your way around

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md). Run the tests with `blood test --engine native`.

## License

[MIT](LICENSE)
