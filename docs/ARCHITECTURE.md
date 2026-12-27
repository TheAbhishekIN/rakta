# How Rakta is put together

    src/            Blood: every decision
      main.blood      starts the app
      app/            state, buttons and events, carrying out effects, which windows are open
      agent/          the loop, the safety rules, the prompt, instant commands
      providers/      the list of AI companies, requests, answers
      screens/        the bar, the overlay, the Settings window
      store/          the person's settings
      mac/            the door to the Objective-C layer
    mac/            Objective-C: one file per job (screen, hands, reader, voice, keychain, ...)
    assets/         icon and app information
    scripts/        build.sh, icon.swift

## One request, from start to end

1. `app/events.blood` receives words from the microphone and calls `Agent.start`.
2. `agent/instant.blood` handles simple ones, such as "open Safari", without a model.
3. Otherwise the agent asks for a look: `mac/reader.m` lists the app's items and `mac/screen.m` holds a picture.
4. `agent/prompt.blood` writes the message, `providers/requests.blood` wraps it, and `mac/network.m` adds the key and the picture and sends it.
5. The model answers with one JSON object per line. Each step runs as soon as its line is complete.
6. `agent/safety.blood` checks every step: allow, ask or refuse.
7. `mac/hands.m` does it. `mac/screen.m` says whether the screen changed. The agent looks again until the model says done, and it stops when nothing it does has an effect.

## Rules that keep it simple

- **The agent only decides.** Its functions return effects, and `app/effects.blood` carries them out. That is why
  `agent/agent_tests.blood` can test everything without a Mac, a network or a model.
- **Objective-C never decides.** It does one thing and reports back with an event.
- **Everything has an id.** An answer to something already cancelled no longer matches, so it is ignored.
- **Keys and pictures never enter Blood.** `mac/network.m` fills them in at the last moment.

- **Waiting is mostly the model thinking.** Models think before they answer unless they are told not to, and each
  company has its own words for that: see `less_thinking` in `src/providers/requests.blood`. Fastest asks for as little
  as possible. After a step that failed, Rakta allows a little more.
- **Press first, mouse second.** `mac/hands.m` presses the button around the place through accessibility. Only when that
  is not possible, or changed nothing, it uses the mouse. macOS drops mouse clicks without the permission for all apps,
  so after two steps without effect Rakta stops and names the switch.
- **A page is invisible until the browser is asked.** Chrome and its relatives describe only their own toolbar until
  `AXEnhancedUserInterface` is set, and Electron apps until `AXManualAccessibility` is. Chrome needs two seconds after
  that. `mac/reader.m` asks when the bar opens and switches it off again when the bar closes.
- **Without the permission for all apps, use accessibility for everything.** Clicks, Return, shortcuts and scrolling each
  have a way without the mouse or keys in `mac/hands.m`. `last run.log` says which way every step went.
- **The Dock covers the screen.** macOS lists an invisible, full-size Dock window above every app. `owner_at` skips it.
- **A page is scrolled by its words.** Chrome has no scroll bar to move and cuts every frame off at the window's edge, so
  what lies further down cannot be seen there. The place of a text's first letter is still true. `scroll_page` finds the
  words that far away and asks Chrome to show them, which puts them in the middle of the window.
- **Dragging follows the pointer.** Blood's windows never pass on "mouse was dragged" events, so `mac/menubar.m` reads
  the pointer from the press until the button is let go.
- **An address beats typing.** Pages and searches are opened by their address. When macOS drops
  keys, Return in a page's search field presses the Search button beside it, because Chrome has no accessibility action
  for Return.
- **A permission can be for one app only.** Since macOS 27.3 the person can let Rakta control some apps and not
  others. `rk_may_control` in `mac/permissions.m` asks about the app in front before each step. When the answer is
  no, `Agent.locked_out` lets macOS ask the person, and "try again" starts the request over.
- **Text from outside is never trusted to be plain English.** `str.push_byte` stops the whole app on any letter
  outside ASCII. Collect bytes in `std.bytes.Bytes`, or copy whole pieces of the text.

When Rakta stops by itself, the line that caused it is in `~/Library/Logs/Rakta/last crash.log`.

## Where to change things

| To change | Open |
|---|---|
| what counts as risky | `src/agent/safety.blood` |
| how the model is told to behave | `src/agent/prompt.blood` |
| a provider | `src/providers/catalog.blood` |
| the bar's look | `src/screens/bar.blood` |
| the blood drop, also as a cursor | `src/screens/drop.blood` |
| commands that need no model | `src/agent/instant.blood` |
| where the bar sits, and dragging | `src/app/events.blood` (`bar_place`), `mac/menubar.m` |
| a new kind of step | `src/agent/action.blood`, `src/agent/safety.blood`, `src/agent/prompt.blood`, `mac/hands.m` |

## Tests

    blood test --engine native
