// The native half (crates/glass-ios/src/ffi.rs, where each of these is described). Strings
// returned are given back to glass_free.
#ifndef GLASS_H
#define GLASS_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct {
  float x, y;
  uint32_t shape;
  uint8_t flags;
  uint8_t stream;
} GlassCursor;

typedef void (*GlassOnPicture)(void *_Nullable context, int32_t stream, const void *_Nonnull picture);

void glass_free(char *_Nullable s);
void glass_init(const char *_Nonnull dir, const char *_Nonnull name, const char *_Nonnull base);
void glass_screen_hz(float hz);

char *_Nullable glass_resolve(const char *_Nonnull what);
char *_Nullable glass_machines(const char *_Nonnull dns);
bool glass_is_glass(const char *_Nonnull dns);
char *_Nullable glass_saved(void);
char *_Nullable glass_peek(const char *_Nonnull target, const char *_Nullable have);
void glass_forget(const char *_Nonnull id, const char *_Nonnull dns);
char *_Nullable glass_nearby_id(const char *_Nonnull key);

char *_Nullable glass_sign_in(void);
char *_Nullable glass_sign_in_done(void);
char *_Nullable glass_passkey_options(void);
char *_Nullable glass_passkey_sign_in(const char *_Nonnull passkey);
char *_Nullable glass_delete_account(const char *_Nonnull passkey);
char *_Nullable glass_open_options(int64_t id);
char *_Nullable glass_open_with(int64_t id, const char *_Nonnull cmd, const char *_Nonnull passkey);
bool glass_signed_in(void);
char *_Nullable glass_account_computers(void);
void glass_sign_out(void);

int64_t glass_open(const char *_Nonnull target, bool sound);
void glass_close(int64_t id);
char *_Nullable glass_next(int64_t id);
void glass_confirmed(bool yes);
void glass_show(int64_t id, GlassOnPicture _Nullable call, void *_Nullable context);
bool glass_cursor(int64_t id, GlassCursor *_Nonnull out);
void glass_control(int64_t id, const char *_Nonnull msg);
void glass_sound(int64_t id, bool on);
void glass_pointer(int64_t id, int32_t kind, int32_t button, float a, float b);
void glass_gesture(int64_t id, int32_t kind, int32_t phase, float value);
void glass_key(int64_t id, int32_t keycode, bool down);
void glass_type(int64_t id, const char *_Nonnull what, bool chord);
void glass_send_file(int64_t id, const char *_Nonnull path);
void glass_paste_image(int64_t id, const char *_Nonnull mime, const uint8_t *_Nonnull bytes, size_t len);

// Notifications
char *_Nullable glass_proof(const char *_Nonnull dns);
char *_Nullable glass_act(const char *_Nonnull target, const char *_Nonnull act, const char *_Nullable proof);

// Pencil, drawing and games
void glass_pen(int64_t id, bool near, bool eraser, float pressure, int8_t tilt_x, int8_t tilt_y, float twist);
void glass_gamepad(int64_t id, int32_t pad, int32_t kind, int32_t index, float value);

// Files and the clipboard
void glass_send_file_to(int64_t id, const char *_Nonnull path, const char *_Nonnull dir);
void glass_stop_file(int64_t id, uint32_t file);
void glass_again(int64_t id);
typedef void (*GlassTake)(void *_Nullable context, const uint8_t *_Nonnull bytes, size_t len);
bool glass_clipboard_image(int64_t id, GlassTake _Nonnull take, void *_Nullable context);

// Sound
void glass_mic(int64_t id, uint32_t seq, const int16_t *_Nonnull samples, size_t count);

// Displays
void glass_move(int64_t id, int32_t stream, float x, float y);
uint64_t glass_sharp_now(int64_t id, int32_t stream);
char *_Nullable glass_sharp(int64_t id, int32_t stream, uint64_t have);

// Dictation
void glass_text(int64_t id, const char *_Nonnull what);

// The computer: waking one, signing in with a company account, its console.
char *_Nullable glass_macs(const char *_Nonnull target);
char *_Nullable glass_wake(const char *_Nonnull by, const char *_Nonnull macs);
char *_Nullable glass_company(const char *_Nonnull target);
char *_Nullable glass_sso_start(const char *_Nonnull target);
char *_Nullable glass_sso_finish(const char *_Nonnull target, const char *_Nonnull code, const char *_Nonnull verifier);
char *_Nullable glass_directory(const char *_Nonnull target, const char *_Nonnull user, const char *_Nonnull password);
char *_Nullable glass_console(const char *_Nonnull target);

// The terminal, and the computer's web ports
typedef struct {
  int32_t kind;
  uint64_t shell;
  int64_t value;
  bool fresh;
  uint8_t *_Nullable bytes;
  size_t len;
} GlassSaid;
bool glass_shell_next(int64_t id, GlassSaid *_Nonnull out);
void glass_shell_free(uint8_t *_Nullable bytes, size_t len);
char *_Nullable glass_port_open(int64_t id, uint16_t port, uint16_t local);
void glass_port_close(int64_t id, uint16_t port);

#endif
