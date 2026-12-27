// Everything Blood is allowed to ask of macOS. One section per file in this folder.
//
// Rules for the whole folder:
// - Blood calls these functions from the main thread. None of them wait for slow work.
// - Slow work answers later with an event: one JSON object, read with rk_next_event.
// - API keys and screen pictures never cross into Blood. They stay in this folder.
#pragma once
#include <stddef.h>
#include <stdint.h>

// events.m: the queue of answers, and the pipe that wakes Blood when one arrives.
int32_t rk_wake_fd(void);
uint64_t rk_next_event(uint8_t *out, size_t cap);

// permissions.m: what macOS lets Rakta do. Names: screen, control, microphone, speech.
uint64_t rk_permissions(uint8_t *out, size_t cap);
void rk_ask_permission(const uint8_t *name, size_t len);

// keychain.m: API keys. The key is typed into a native password box, never into Blood.
void rk_ask_for_key(const uint8_t *provider, size_t provider_len, const uint8_t *title, size_t title_len);
uint64_t rk_has_key(const uint8_t *provider, size_t len);
void rk_delete_key(const uint8_t *provider, size_t len);

// network.m: streaming HTTPS to the model.
void rk_http_send(uint64_t id, const uint8_t *request_json, size_t len);
void rk_http_cancel(uint64_t id);
void rk_http_warm(const uint8_t *address, size_t len);

// screen.m: the live screen.
void rk_screen_start(void);
void rk_screen_stop(void);
uint64_t rk_screen_hold_frame(uint8_t *out, size_t cap);
void rk_screen_wait_quiet(uint64_t id, uint64_t quiet_ms, uint64_t limit_ms);
uint64_t rk_display(uint8_t *out, size_t cap);
uint64_t rk_wants_less_motion(void);

// reader.m: the buttons, fields and words in the app in front.
void rk_read_app(uint64_t id);

// hands.m: clicks, keys, scrolling and opening apps.
void rk_act(uint64_t id, const uint8_t *action_json, size_t len);
void rk_stop_hands(void);
void rk_set_pointer_speed(uint64_t points_per_second);

// takeover.m: notices the person's own mouse, and Esc pressed twice.
uint64_t rk_watch_person(void);

// voice.m and speaker.m: microphone to text, and text to speech.
void rk_listen_start(const uint8_t *locale, size_t len, uint64_t allow_online, uint64_t cancel_echo);
void rk_listen_finish(void);
void rk_listen_stop(void);
void rk_speak(const uint8_t *text, size_t len);
void rk_speak_stop(void);

// settings.m: the person's choices, as one JSON text.
uint64_t rk_settings_read(uint8_t *out, size_t cap);
void rk_settings_save(const uint8_t *json, size_t len);

// log.m: why Rakta ended by itself. Answers 1 when the last run did.
uint64_t rk_log_start(void);
void rk_log_clean_end(void);

// menubar.m: the menu bar icon, the global shortcut, and small app chores.
void rk_menubar_start(void);
void rk_menubar_state(const uint8_t *state, size_t len);
uint64_t rk_set_shortcut(uint64_t choice);
void rk_raise_bar(void);
void rk_place_bar(double left, double top);
void rk_show_self(void);
void rk_copy_text(const uint8_t *text, size_t len);
uint64_t rk_open_at_login(uint64_t choice); // 0 off, 1 on, 2 only ask; answers with 1 if it is on
void rk_quit(void);
