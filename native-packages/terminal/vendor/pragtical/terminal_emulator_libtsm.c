#include "terminal_emulator.h"

#include <libtsm.h>

#include <errno.h>
#include <limits.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define TERMINAL_NAME_MAX 256
#define TERMINAL_CHECKPOINT_VERSION 1u
#define TERMINAL_CHECKPOINT_HEADER_SIZE 32u
#define TERMINAL_CHECKPOINT_MAX_HISTORY (256u * 1024u * 1024u)

/* XKB keysyms are protocol values, not platform types. Keep this small
 * translation table local so the Windows terminal build does not need the
 * optional xkbcommon development headers. libtsm itself supplies the same
 * values through its own optional header fallback. */
enum {
  TERMINAL_KEYSYM_NO_SYMBOL = 0x00000000u,
  TERMINAL_KEYSYM_BACKSPACE = 0x0000ff08u,
  TERMINAL_KEYSYM_TAB       = 0x0000ff09u,
  TERMINAL_KEYSYM_RETURN    = 0x0000ff0du,
  TERMINAL_KEYSYM_ESCAPE    = 0x0000ff1bu,
  TERMINAL_KEYSYM_HOME      = 0x0000ff50u,
  TERMINAL_KEYSYM_LEFT      = 0x0000ff51u,
  TERMINAL_KEYSYM_UP        = 0x0000ff52u,
  TERMINAL_KEYSYM_RIGHT     = 0x0000ff53u,
  TERMINAL_KEYSYM_DOWN      = 0x0000ff54u,
  TERMINAL_KEYSYM_PAGE_UP   = 0x0000ff55u,
  TERMINAL_KEYSYM_PAGE_DOWN = 0x0000ff56u,
  TERMINAL_KEYSYM_END       = 0x0000ff57u,
  TERMINAL_KEYSYM_INSERT    = 0x0000ff63u,
  TERMINAL_KEYSYM_DELETE    = 0x0000ffffu,
  TERMINAL_KEYSYM_KP_TAB    = 0x0000ff89u,
  TERMINAL_KEYSYM_KP_ENTER  = 0x0000ff8du,
  TERMINAL_KEYSYM_F1         = 0x0000ffbeu,
  TERMINAL_KEYSYM_F2         = 0x0000ffbfu,
  TERMINAL_KEYSYM_F3         = 0x0000ffc0u,
  TERMINAL_KEYSYM_F4         = 0x0000ffc1u,
  TERMINAL_KEYSYM_F5         = 0x0000ffc2u,
  TERMINAL_KEYSYM_F6         = 0x0000ffc3u,
  TERMINAL_KEYSYM_F7         = 0x0000ffc4u,
  TERMINAL_KEYSYM_F8         = 0x0000ffc5u,
  TERMINAL_KEYSYM_F9         = 0x0000ffc6u,
  TERMINAL_KEYSYM_F10        = 0x0000ffc7u,
  TERMINAL_KEYSYM_F11        = 0x0000ffc8u,
  TERMINAL_KEYSYM_F12        = 0x0000ffc9u
};

enum {
  TERMINAL_EMULATOR_CURSOR_SOLID = 0,
  TERMINAL_EMULATOR_CURSOR_HIDDEN = 1,
  TERMINAL_EMULATOR_CURSOR_BLINKING = 2,
  TERMINAL_EMULATOR_KEYS_NORMAL = 0,
  TERMINAL_EMULATOR_KEYS_APPLICATION = 1,
  TERMINAL_EMULATOR_MOUSE_NONE = 0,
  TERMINAL_EMULATOR_MOUSE_X10 = 1,
  TERMINAL_EMULATOR_MOUSE_NORMAL = 2,
  TERMINAL_EMULATOR_MOUSE_BUTTON = 3,
  TERMINAL_EMULATOR_MOUSE_ANY = 4,
  TERMINAL_EMULATOR_MOUSE_ENCODING_DEFAULT = 0,
  TERMINAL_EMULATOR_MOUSE_ENCODING_SGR = 1,
  TERMINAL_EMULATOR_PASTE_NORMAL = 0,
  TERMINAL_EMULATOR_PASTE_BRACKETED = 1
};

static const uint8_t terminal_checkpoint_magic[8] = {
  'P', 'T', 'S', 'M', 'C', 'P', 0, 0
};

enum terminal_history_event {
  TERMINAL_HISTORY_FEED = 1,
  TERMINAL_HISTORY_RESIZE,
  TERMINAL_HISTORY_SCROLLBACK,
  TERMINAL_HISTORY_CLEAR_SCROLLBACK,
  TERMINAL_HISTORY_CLEAR,
  TERMINAL_HISTORY_RESET
};

typedef union terminal_color {
  struct {
    uint8_t attributes;
    union {
      struct {
        uint8_t r;
        uint8_t g;
        uint8_t b;
      } rgb;
      uint8_t index;
    } value;
  } parts;
  uint32_t value;
} terminal_color_t;

#define TERMINAL_ATTRIBUTE_UNSET_COLOR 0
#define TERMINAL_ATTRIBUTE_INVERSE_COLOR 1
#define TERMINAL_ATTRIBUTE_INDEX_COLOR 2
#define TERMINAL_ATTRIBUTE_RGB_COLOR 3
#define TERMINAL_ATTRIBUTE_BOLD 8
#define TERMINAL_ATTRIBUTE_ITALIC 16
#define TERMINAL_ATTRIBUTE_UNDERLINE 32
#define TERMINAL_ATTRIBUTE_SELECTED 64

typedef struct terminal_history {
  uint8_t* data;
  size_t length;
  size_t capacity;
  int disabled;
} terminal_history_t;

typedef struct terminal_emulator {
  struct tsm_screen* screen;
  struct tsm_vte* vte;
  int columns;
  int rows;
  int scrollback_limit;
  int closed;
  int debug;
  char name[TERMINAL_NAME_MAX];
  terminal_history_t history;
  terminal_emulator_input_callback input_callback;
  void* input_callback_data;
  int replaying;
} terminal_t;

static int terminal_emulator_feed_internal(terminal_t* terminal,
    const char* data, size_t length, int record);

static void write_callback(struct tsm_vte* vte, const char* data, size_t length,
    void* user_data) {
  (void)vte;
  terminal_t* terminal = (terminal_t*)user_data;
  if (!terminal || terminal->closed || !data || !length)
    return;
  if (terminal->replaying)
    return;
  if (terminal->input_callback) {
    terminal->input_callback(data, (int)length, terminal->input_callback_data);
  }
}

static void osc_callback(struct tsm_vte* vte, const char* data, size_t length,
    void* user_data) {
  (void)vte;
  terminal_t* terminal = (terminal_t*)user_data;
  if (!terminal || !data || length < 2)
    return;

  size_t separator = 0;
  while (separator < length && data[separator] != ';')
    ++separator;
  if (separator == 0 || separator >= length ||
      (data[0] != '0' && data[0] != '2'))
    return;

  size_t title_length = length - separator - 1;
  if (title_length >= sizeof(terminal->name))
    title_length = sizeof(terminal->name) - 1;
  memcpy(terminal->name, &data[separator + 1], title_length);
  terminal->name[title_length] = 0;
}

static void mouse_callback(struct tsm_vte* vte,
    enum tsm_mouse_track_mode track_mode, bool track_pixels, void* user_data) {
  (void)vte;
  (void)track_mode;
  (void)track_pixels;
  (void)user_data;
}

static void write_u32(uint8_t* data, uint32_t value) {
  data[0] = (uint8_t)(value >> 0);
  data[1] = (uint8_t)(value >> 8);
  data[2] = (uint8_t)(value >> 16);
  data[3] = (uint8_t)(value >> 24);
}

static uint32_t read_u32(const uint8_t* data) {
  return ((uint32_t)data[0] << 0)
    | ((uint32_t)data[1] << 8)
    | ((uint32_t)data[2] << 16)
    | ((uint32_t)data[3] << 24);
}

static int history_reserve(terminal_history_t* history, size_t amount) {
  if (amount > TERMINAL_CHECKPOINT_MAX_HISTORY)
    return 0;
  if (amount <= history->capacity)
    return 1;

  size_t capacity = history->capacity ? history->capacity : 4096;
  while (capacity < amount) {
    if (capacity > TERMINAL_CHECKPOINT_MAX_HISTORY / 2) {
      capacity = TERMINAL_CHECKPOINT_MAX_HISTORY;
      break;
    }
    capacity *= 2;
  }
  uint8_t* data = realloc(history->data, capacity);
  if (!data)
    return 0;
  history->data = data;
  history->capacity = capacity;
  return 1;
}

static int history_append(terminal_history_t* history, unsigned int type,
    const void* data, size_t length) {
  if (history->disabled) return 1;
  if (length > UINT32_MAX || history->length > SIZE_MAX - 5 - length)
    return 0;
  size_t required = history->length + 5 + length;
  if (!history_reserve(history, required))
    return 0;
  history->data[history->length] = (uint8_t)type;
  write_u32(&history->data[history->length + 1], (uint32_t)length);
  if (length)
    memcpy(&history->data[history->length + 5], data, length);
  history->length = required;
  return 1;
}

static int history_append_u32(terminal_history_t* history, unsigned int type,
    uint32_t value) {
  uint8_t data[4];
  write_u32(data, value);
  return history_append(history, type, data, sizeof(data));
}

static int history_append_resize(terminal_history_t* history, int columns,
    int rows) {
  uint8_t data[8];
  write_u32(&data[0], (uint32_t)columns);
  write_u32(&data[4], (uint32_t)rows);
  return history_append(history, TERMINAL_HISTORY_RESIZE, data, sizeof(data));
}

static int history_valid(const uint8_t* data, size_t length) {
  size_t offset = 0;
  while (offset < length) {
    if (length - offset < 5)
      return 0;
    unsigned int type = data[offset];
    uint32_t event_length = read_u32(&data[offset + 1]);
    offset += 5;
    if ((size_t)event_length > length - offset)
      return 0;
    switch (type) {
      case TERMINAL_HISTORY_FEED:
        break;
      case TERMINAL_HISTORY_RESIZE:
        if (event_length != 8 || !read_u32(&data[offset])
            || !read_u32(&data[offset + 4]))
          return 0;
        break;
      case TERMINAL_HISTORY_SCROLLBACK:
        if (event_length != 4)
          return 0;
        break;
      case TERMINAL_HISTORY_CLEAR_SCROLLBACK:
      case TERMINAL_HISTORY_CLEAR:
      case TERMINAL_HISTORY_RESET:
        if (event_length != 0)
          return 0;
        break;
      default:
        return 0;
    }
    offset += event_length;
  }
  return offset == length;
}

static unsigned int current_scrollback(const terminal_t* terminal) {
  unsigned int count = tsm_screen_sb_get_line_count(terminal->screen);
  unsigned int position = tsm_screen_sb_get_line_pos(terminal->screen);
  return position > count ? 0 : count - position;
}

static void set_scrollback(terminal_t* terminal, unsigned int target) {
  unsigned int count = tsm_screen_sb_get_line_count(terminal->screen);
  if (target > count)
    target = count;
  unsigned int current = current_scrollback(terminal);
  if (target > current)
    tsm_screen_sb_up(terminal->screen, target - current);
  else if (current > target)
    tsm_screen_sb_down(terminal->screen, current - target);
}

static int estimate_shifts(terminal_t* terminal, const uint64_t* before,
    unsigned int before_count, unsigned int old_scrollback) {
  unsigned int after_scrollback = tsm_screen_sb_get_line_count(terminal->screen);
  int shifts = after_scrollback > old_scrollback
    ? (int)(after_scrollback - old_scrollback) : 0;
  unsigned int rows = (unsigned int)terminal->rows;
  if (!before || before_count != rows || rows < 2)
    return shifts;

  uint64_t* after = malloc(sizeof(*after) * rows);
  if (!after)
    return shifts;
  for (unsigned int row = 0; row < rows; ++row)
    after[row] = tsm_screen_get_row_id(terminal->screen, row);

  unsigned int best_matches = 0;
  unsigned int best_shift = 0;
  for (unsigned int shift = 1; shift < rows; ++shift) {
    unsigned int matches = 0;
    for (unsigned int row = 0; row + shift < rows; ++row)
      if (after[row] && after[row] == before[row + shift])
        ++matches;
    if (matches > best_matches) {
      best_matches = matches;
      best_shift = shift;
    }
  }
  free(after);
  if (best_matches >= 2 && (int)best_shift > shifts)
    shifts = (int)best_shift;
  return shifts;
}

static int terminal_emulator_feed_internal(terminal_t* terminal,
    const char* data, size_t length, int record) {
  if (!terminal || terminal->closed || !data || length > INT_MAX)
    return 0;

  if (record && terminal->debug && length) {
    FILE* file = fopen("terminal.log", "ab");
    if (file) {
      fwrite(data, 1, length, file);
      fclose(file);
    }
  }

  unsigned int rows = (unsigned int)terminal->rows;
  uint64_t* before = rows ? malloc(sizeof(*before) * rows) : NULL;
  if (before) {
    for (unsigned int row = 0; row < rows; ++row)
      before[row] = tsm_screen_get_row_id(terminal->screen, row);
  }
  unsigned int old_scrollback = tsm_screen_sb_get_line_count(terminal->screen);

  if (record && !terminal->replaying
      && !history_append(&terminal->history, TERMINAL_HISTORY_FEED,
        data, length)) {
    free(before);
    return 0;
  }
  tsm_vte_input(terminal->vte, data, length);
  int shifts = estimate_shifts(terminal, before, rows, old_scrollback);
  free(before);
  return shifts;
}

typedef struct terminal_draw_context {
  terminal_t* terminal;
  terminal_emulator_line_callback callback;
  void* user_data;
  unsigned int scrollback;
  int source_first;
  int source_last;
  int first_row;
  int last_row;
  int emitted;
  int pending;
  int pending_row;
  int pending_column;
  int pending_cells;
  uint64_t pending_style;
  char* pending_text;
  size_t pending_length;
  size_t pending_capacity;
  int last_started_row;
} terminal_draw_context_t;

static void flush_pending_line(terminal_draw_context_t* context) {
  if (!context->pending)
    return;
  context->callback(context->pending_row, context->pending_column,
    context->pending_cells, context->pending_style,
    context->pending_text, (int)context->pending_length, 0,
    context->user_data);
  context->pending = 0;
  context->pending_length = 0;
  context->pending_cells = 0;
}

static terminal_color_t color_from_attr(const terminal_t* terminal, int8_t code,
    uint8_t r, uint8_t g, uint8_t b, int foreground) {
  terminal_color_t color = {0};
  if ((foreground && code == TSM_COLOR_FOREGROUND)
      || (!foreground && code == TSM_COLOR_BACKGROUND)) {
    color.parts.attributes = TERMINAL_ATTRIBUTE_UNSET_COLOR;
  } else if (code >= 0 && code < TSM_COLOR_NUM
      && !(code < 16 && tsm_vte_get_palette((struct tsm_vte*)terminal->vte)
        && !strcmp(tsm_vte_get_palette((struct tsm_vte*)terminal->vte), "custom"))) {
    color.parts.attributes = TERMINAL_ATTRIBUTE_INDEX_COLOR;
    color.parts.value.index = (uint8_t)code;
  } else {
    color.parts.attributes = TERMINAL_ATTRIBUTE_RGB_COLOR;
    color.parts.value.rgb.r = r;
    color.parts.value.rgb.g = g;
    color.parts.value.rgb.b = b;
  }
  return color;
}

static uint64_t style_from_attr(const terminal_t* terminal,
    const struct tsm_screen_attr* attr) {
  terminal_color_t foreground = color_from_attr(terminal, attr->fccode, attr->fr,
    attr->fg, attr->fb, 1);
  terminal_color_t background = color_from_attr(terminal, attr->bccode, attr->br,
    attr->bg, attr->bb, 0);
  if (attr->inverse != attr->selected) {
    /* Defaults need an explicit opposite-role marker after swapping. */
    if (foreground.parts.attributes == TERMINAL_ATTRIBUTE_UNSET_COLOR)
      foreground.parts.attributes = TERMINAL_ATTRIBUTE_INVERSE_COLOR;
    if (background.parts.attributes == TERMINAL_ATTRIBUTE_UNSET_COLOR)
      background.parts.attributes = TERMINAL_ATTRIBUTE_INVERSE_COLOR;
    terminal_color_t swapped = foreground;
    foreground = background;
    background = swapped;
  }
  if (attr->selected) foreground.parts.attributes |= TERMINAL_ATTRIBUTE_SELECTED;
  if (attr->bold)
    foreground.parts.attributes |= TERMINAL_ATTRIBUTE_BOLD;
  if (attr->italic)
    foreground.parts.attributes |= TERMINAL_ATTRIBUTE_ITALIC;
  if (attr->underline)
    foreground.parts.attributes |= TERMINAL_ATTRIBUTE_UNDERLINE;
  return ((uint64_t)background.value << 32) | foreground.value;
}

static int draw_cell(struct tsm_screen* screen, uint64_t id,
    const uint32_t* chars, size_t length, unsigned int width,
    unsigned int posx, unsigned int posy, const struct tsm_screen_attr* attr,
    tsm_age_t age, void* user_data) {
  (void)screen;
  (void)id;
  (void)age;
  terminal_draw_context_t* context = (terminal_draw_context_t*)user_data;
  if ((int)posy < context->source_first
      || (int)posy > context->source_last)
    return 0;
  int row = (int)posy - (int)context->scrollback;
  if (context->pending && row != context->pending_row)
    flush_pending_line(context);
  if (row < context->first_row || row > context->last_row)
    return 0;

  char text[64];
  size_t text_length = 0;
  text[0] = 0;
  if (length) {
    for (size_t i = 0; i < length && text_length + 4 < sizeof(text); ++i)
      text_length += tsm_ucs4_to_utf8(chars[i], &text[text_length]);
  } else if (width) {
    text[0] = ' ';
    text_length = 1;
  }
  uint64_t style = style_from_attr(context->terminal, attr);
  if (!context->pending || context->pending_style != style
      || context->pending_row != row
      || context->pending_column + context->pending_cells != (int)posx) {
    flush_pending_line(context);
    context->pending = 1;
    context->pending_row = row;
    context->pending_column = (int)posx;
    context->pending_cells = 0;
    context->pending_style = style;
    if (context->last_started_row != row) {
      ++context->emitted;
      context->last_started_row = row;
    }
  }
  if (text_length > context->pending_capacity - context->pending_length) {
    flush_pending_line(context);
    context->pending = 1;
    context->pending_row = row;
    context->pending_column = (int)posx;
    context->pending_cells = 0;
    context->pending_style = style;
  }
  if (text_length <= context->pending_capacity - context->pending_length) {
    memcpy(&context->pending_text[context->pending_length], text,
      text_length);
    context->pending_length += text_length;
    context->pending_cells += (int)width;
  }
  return 0;
}

static void terminal_emulator_clear_internal(terminal_t* terminal) {
  tsm_screen_clear_sb(terminal->screen);
  tsm_screen_erase_screen(terminal->screen, false);
  tsm_screen_move_to(terminal->screen, 0, 0);
  terminal->name[0] = 0;
}

static void terminal_emulator_reset_internal(terminal_t* terminal) {
  tsm_vte_hard_reset(terminal->vte);
  terminal->name[0] = 0;
}

static int replay_history(terminal_t* terminal, const uint8_t* data,
    size_t length) {
  size_t offset = 0;
  terminal->replaying = 1;
  while (offset < length) {
    unsigned int type = data[offset++];
    uint32_t event_length = read_u32(&data[offset]);
    offset += 4;
    const uint8_t* payload = &data[offset];
    offset += event_length;
    switch (type) {
      case TERMINAL_HISTORY_FEED:
        terminal_emulator_feed_internal(terminal, (const char*)payload,
          event_length, 0);
        break;
      case TERMINAL_HISTORY_RESIZE:
        terminal->columns = (int)read_u32(payload);
        terminal->rows = (int)read_u32(&payload[4]);
        if (tsm_screen_resize(terminal->screen, (unsigned int)terminal->columns,
            (unsigned int)terminal->rows)) {
          terminal->replaying = 0;
          return 0;
        }
        break;
      case TERMINAL_HISTORY_SCROLLBACK:
        set_scrollback(terminal, read_u32(payload));
        break;
      case TERMINAL_HISTORY_CLEAR_SCROLLBACK:
        tsm_screen_clear_sb(terminal->screen);
        break;
      case TERMINAL_HISTORY_CLEAR:
        terminal_emulator_clear_internal(terminal);
        break;
      case TERMINAL_HISTORY_RESET:
        terminal_emulator_reset_internal(terminal);
        break;
    }
  }
  terminal->replaying = 0;
  return 1;
}

terminal_emulator_t* terminal_emulator_new(
    int columns, int rows, int scrollback_limit, const char* term) {
  (void)term;
  if (columns <= 0 || rows <= 0 || scrollback_limit < 0)
    return NULL;
  terminal_t* terminal = calloc(1, sizeof(*terminal));
  if (!terminal)
    return NULL;
  if (tsm_screen_new(&terminal->screen, NULL, NULL)
      || tsm_screen_resize(terminal->screen, (unsigned int)columns,
        (unsigned int)rows)) {
    tsm_screen_unref(terminal->screen);
    free(terminal);
    return NULL;
  }
  terminal->columns = columns;
  terminal->rows = rows;
  terminal->scrollback_limit = scrollback_limit;
  tsm_screen_set_max_sb(terminal->screen, (unsigned int)scrollback_limit);
  if (tsm_vte_new(&terminal->vte, terminal->screen, write_callback, terminal,
      NULL, NULL)) {
    tsm_screen_unref(terminal->screen);
    free(terminal);
    return NULL;
  }
  tsm_vte_set_osc_cb(terminal->vte, osc_callback, terminal);
  tsm_vte_set_mouse_cb(terminal->vte, mouse_callback, terminal);
  /* Backspace is DEL (0x7f), as xterm and Windows Terminal send it; BS (0x08)
   * is Ctrl+Backspace (word delete) to ConPTY and readline. */
  tsm_vte_set_backspace_sends_delete(terminal->vte, true);
  return (terminal_emulator_t*)terminal;
}

void terminal_emulator_free(terminal_emulator_t* emulator) {
  terminal_t* terminal = (terminal_t*)emulator;
  if (!terminal)
    return;
  if (!terminal->closed)
    terminal_emulator_close(emulator);
  free(terminal->history.data);
  free(terminal);
}

void terminal_emulator_set_debug(terminal_emulator_t* emulator, int enabled) {
  terminal_t* terminal = (terminal_t*)emulator;
  if (terminal)
    terminal->debug = enabled;
}

void terminal_emulator_set_input_callback(terminal_emulator_t* emulator,
    terminal_emulator_input_callback callback, void* user_data) {
  terminal_t* terminal = (terminal_t*)emulator;
  if (!terminal)
    return;
  terminal->input_callback = callback;
  terminal->input_callback_data = user_data;
}

void terminal_emulator_set_default_colors(terminal_emulator_t* emulator,
    uint32_t foreground, uint32_t background) {
  terminal_t* terminal = (terminal_t*)emulator;
  if (terminal && !terminal->closed)
    tsm_vte_set_default_colors(terminal->vte, foreground, background);
}

int terminal_emulator_feed(terminal_emulator_t* emulator,
    const char* data, size_t length) {
  return terminal_emulator_feed_internal((terminal_t*)emulator, data, length, 1);
}

void terminal_emulator_disable_checkpoints(terminal_emulator_t* emulator) {
  terminal_t* terminal = (terminal_t*)emulator;
  if (!terminal || terminal->closed) return;
  free(terminal->history.data);
  terminal->history.data = NULL;
  terminal->history.length = 0;
  terminal->history.capacity = 0;
  terminal->history.disabled = 1;
}

size_t terminal_emulator_checkpoint_size(terminal_emulator_t* emulator) {
  terminal_t* terminal = (terminal_t*)emulator;
  if (!terminal || terminal->closed || terminal->history.disabled || terminal->history.length
      > SIZE_MAX - TERMINAL_CHECKPOINT_HEADER_SIZE)
    return 0;
  return TERMINAL_CHECKPOINT_HEADER_SIZE + terminal->history.length;
}

int terminal_emulator_checkpoint(terminal_emulator_t* emulator, void* data,
    size_t size, size_t* written) {
  terminal_t* terminal = (terminal_t*)emulator;
  size_t required = terminal_emulator_checkpoint_size(emulator);
  if (written)
    *written = required;
  if (!terminal || !required || !data || size < required)
    return 0;
  uint8_t* output = (uint8_t*)data;
  memcpy(output, terminal_checkpoint_magic, sizeof(terminal_checkpoint_magic));
  write_u32(&output[8], TERMINAL_CHECKPOINT_VERSION);
  write_u32(&output[12], (uint32_t)terminal->columns);
  write_u32(&output[16], (uint32_t)terminal->rows);
  write_u32(&output[20], (uint32_t)terminal->scrollback_limit);
  write_u32(&output[24], (uint32_t)terminal->history.length);
  write_u32(&output[28], current_scrollback(terminal));
  memcpy(&output[TERMINAL_CHECKPOINT_HEADER_SIZE], terminal->history.data,
    terminal->history.length);
  return 1;
}

int terminal_emulator_restore_checkpoint(terminal_emulator_t* emulator,
    const void* data, size_t size) {
  terminal_t* terminal = (terminal_t*)emulator;
  if (!terminal || terminal->closed || terminal->history.disabled || !data
      || size < TERMINAL_CHECKPOINT_HEADER_SIZE)
    return 0;
  const uint8_t* input = (const uint8_t*)data;
  if (memcmp(input, terminal_checkpoint_magic, sizeof(terminal_checkpoint_magic))
      || read_u32(&input[8]) != TERMINAL_CHECKPOINT_VERSION)
    return 0;
  uint32_t columns = read_u32(&input[12]);
  uint32_t rows = read_u32(&input[16]);
  uint32_t scrollback_limit = read_u32(&input[20]);
  uint32_t history_length = read_u32(&input[24]);
  uint32_t scrollback = read_u32(&input[28]);
  if (!columns || !rows || columns > INT_MAX || rows > INT_MAX
      || scrollback_limit > INT_MAX
      || history_length > size - TERMINAL_CHECKPOINT_HEADER_SIZE
      || history_length > TERMINAL_CHECKPOINT_MAX_HISTORY
      || history_length != size - TERMINAL_CHECKPOINT_HEADER_SIZE
      || !history_valid(&input[TERMINAL_CHECKPOINT_HEADER_SIZE], history_length))
    return 0;

  uint8_t* history = malloc(history_length ? history_length : 1);
  if (!history)
    return 0;
  memcpy(history, &input[TERMINAL_CHECKPOINT_HEADER_SIZE], history_length);

  terminal->columns = (int)columns;
  terminal->rows = (int)rows;
  terminal->scrollback_limit = (int)scrollback_limit;
  terminal_emulator_reset_internal(terminal);
  tsm_screen_set_max_sb(terminal->screen, scrollback_limit);
  if (tsm_screen_resize(terminal->screen, columns, rows)) {
    free(history);
    return 0;
  }
  /* Reset the entire resized grid before replay, including newly added cells.
   * Otherwise a checkpoint restored into a differently sized emulator can
   * retain the constructor grid's default attributes outside its old width. */
  tsm_screen_erase_screen(terminal->screen, false);
  tsm_screen_move_to(terminal->screen, 0, 0);
  if (!replay_history(terminal, history, history_length)) {
    free(history);
    return 0;
  }
  set_scrollback(terminal, scrollback);
  free(terminal->history.data);
  terminal->history.data = history;
  terminal->history.length = history_length;
  terminal->history.capacity = history_length;
  return 1;
}

static int snapshot_u32(const uint8_t* data, size_t size, size_t* offset,
    uint32_t* value) {
  if (!data || !offset || !value || *offset > size || size - *offset < 4)
    return 0;
  *value = read_u32(&data[*offset]);
  *offset += 4;
  return 1;
}

static int snapshot_codepoint(const uint8_t* data, size_t size, size_t* offset,
    uint32_t* codepoint) {
  if (*offset >= size) return 0;
  uint8_t first = data[(*offset)++];
  if (first < 0x80) { *codepoint = first; return 1; }
  unsigned int count;
  uint32_t value;
  if (first >= 0xc2 && first <= 0xdf) { count = 1; value = first & 0x1f; }
  else if (first >= 0xe0 && first <= 0xef) { count = 2; value = first & 0x0f; }
  else if (first >= 0xf0 && first <= 0xf4) { count = 3; value = first & 0x07; }
  else return 0;
  if (count > size - *offset) return 0;
  for (unsigned int i = 0; i < count; ++i) {
    uint8_t next = data[(*offset)++];
    if ((next & 0xc0) != 0x80) return 0;
    if (i == 0 && ((first == 0xe0 && next < 0xa0)
        || (first == 0xed && next >= 0xa0)
        || (first == 0xf0 && next < 0x90)
        || (first == 0xf4 && next >= 0x90))) return 0;
    value = (value << 6) | (next & 0x3f);
  }
  *codepoint = value;
  return 1;
}

static int snapshot_validate_text(const uint8_t* data, size_t size,
    uint32_t width) {
  if (width == 0) return size == 0;
  if (width > 2 || size == 0) return 0;
  size_t offset = 0;
  uint32_t codepoint = 0;
  if (!snapshot_codepoint(data, size, &offset, &codepoint)) return 0;
  uint32_t expected = tsm_ucs4_get_width(codepoint);
  if (expected == 0) return 0;
  while (offset < size) {
    if (!snapshot_codepoint(data, size, &offset, &codepoint)
        || tsm_ucs4_get_width(codepoint) != 0) return 0;
    /* VS16 widens a narrow character to two columns, as the screen does. */
    if (codepoint == 0xfe0f && expected == 1) expected = 2;
  }
  return expected == width;
}

static void snapshot_color(uint32_t packed, int foreground,
    struct tsm_screen_attr* attr) {
  unsigned int mode = packed & 3u;
  uint8_t* code = foreground ? (uint8_t*)&attr->fccode : (uint8_t*)&attr->bccode;
  uint8_t* red = foreground ? &attr->fr : &attr->br;
  uint8_t* green = foreground ? &attr->fg : &attr->bg;
  uint8_t* blue = foreground ? &attr->fb : &attr->bb;
  if (mode == TERMINAL_ATTRIBUTE_UNSET_COLOR) {
    *code = foreground ? TSM_COLOR_FOREGROUND : TSM_COLOR_BACKGROUND;
  } else if (mode == TERMINAL_ATTRIBUTE_INVERSE_COLOR) {
    /* The packed renderer style swaps colors for inverse and marks defaults. */
    *code = foreground ? TSM_COLOR_BACKGROUND : TSM_COLOR_FOREGROUND;
  } else if (mode == TERMINAL_ATTRIBUTE_INDEX_COLOR) {
    unsigned int index = (packed >> 8) & 0xffu;
    if (index < TSM_COLOR_NUM) {
      *code = (uint8_t)index;
    } else {
      /* libtsm stores the basic palette in the signed color code. Use the
       * equivalent RGB value for extended colors in this lossless grid copy. */
      static const uint8_t cube[] = {0, 95, 135, 175, 215, 255};
      unsigned int r, g, b;
      if (index < 232) {
        unsigned int n = index - 16;
        r = cube[n / 36]; g = cube[(n / 6) % 6]; b = cube[n % 6];
      } else {
        r = g = b = 8 + (index - 232) * 10;
      }
      *code = (uint8_t)-1;
      *red = (uint8_t)r; *green = (uint8_t)g; *blue = (uint8_t)b;
    }
  } else {
    *code = (uint8_t)-1;
    *red = (uint8_t)(packed >> 8);
    *green = (uint8_t)(packed >> 16);
    *blue = (uint8_t)(packed >> 24);
  }
}

static struct tsm_screen_attr snapshot_attr(uint64_t style) {
  uint32_t foreground = (uint32_t)style;
  uint32_t background = (uint32_t)(style >> 32);
  struct tsm_screen_attr attr = {0};
  int inverse = (foreground & 3u) == TERMINAL_ATTRIBUTE_INVERSE_COLOR
    || (background & 3u) == TERMINAL_ATTRIBUTE_INVERSE_COLOR;
  if (inverse) {
    /* After swapping back, opposite-role default markers are ordinary
     * defaults again. Keeping the marker would invert the defaults twice. */
    snapshot_color((background & 3u) == TERMINAL_ATTRIBUTE_INVERSE_COLOR
      ? (background & ~3u) : background, 1, &attr);
    snapshot_color((foreground & 3u) == TERMINAL_ATTRIBUTE_INVERSE_COLOR
      ? (foreground & ~3u) : foreground, 0, &attr);
    attr.inverse = 1;
  } else {
    snapshot_color(foreground, 1, &attr);
    snapshot_color(background, 0, &attr);
  }
  attr.bold = (foreground & TERMINAL_ATTRIBUTE_BOLD) != 0;
  attr.italic = (foreground & TERMINAL_ATTRIBUTE_ITALIC) != 0;
  attr.underline = (foreground & TERMINAL_ATTRIBUTE_UNDERLINE) != 0;
  return attr;
}

static void snapshot_feed_mode(terminal_t* terminal, const char* value,
    size_t length) {
  terminal_emulator_feed_internal(terminal, value, length, 0);
}

int terminal_emulator_restore_screen_snapshot(terminal_emulator_t* emulator,
    const void* buffer, size_t size) {
  static const uint8_t magic[8] = {'P', 'T', 'S', 'M', 'V', 'T', 'S', 0};
  terminal_t* terminal = (terminal_t*)emulator;
  if (!terminal || terminal->closed || !buffer || size < 64 || size > 3u * 1024u * 1024u)
    return 0;
  const uint8_t* data = buffer;
  if (memcmp(data, magic, sizeof(magic))) return 0;
  size_t offset = 8;
  uint32_t version, columns, rows, cursor_column, cursor_row, cursor_mode;
  uint32_t cursor_keys, keypad, mouse_tracking, mouse_encoding, paste, focus;
  uint32_t alternate, synchronized, win32_input = 0, keyboard_flags = 0;
  if (!snapshot_u32(data, size, &offset, &version)
      || !snapshot_u32(data, size, &offset, &columns)
      || !snapshot_u32(data, size, &offset, &rows)
      || !snapshot_u32(data, size, &offset, &cursor_column)
      || !snapshot_u32(data, size, &offset, &cursor_row)
      || !snapshot_u32(data, size, &offset, &cursor_mode)
      || !snapshot_u32(data, size, &offset, &cursor_keys)
      || !snapshot_u32(data, size, &offset, &keypad)
      || !snapshot_u32(data, size, &offset, &mouse_tracking)
      || !snapshot_u32(data, size, &offset, &mouse_encoding)
      || !snapshot_u32(data, size, &offset, &paste)
      || !snapshot_u32(data, size, &offset, &focus)
      || !snapshot_u32(data, size, &offset, &alternate)
      || !snapshot_u32(data, size, &offset, &synchronized)
      || (version >= 2 && !snapshot_u32(data, size, &offset, &win32_input))
      || (version >= 3 && !snapshot_u32(data, size, &offset, &keyboard_flags))
      || (version != 1 && version != 2 && version != 3)
      || win32_input > 1 || keyboard_flags > 0x1fu
      || columns < 1 || columns > 512 || rows < 1 || rows > 256
      || cursor_column > columns || cursor_row >= rows || cursor_mode > 2
      || cursor_keys > 1 || keypad > 1 || mouse_tracking > 4
      || mouse_encoding > 1 || paste > 1 || focus > 1 || alternate > 1
      || synchronized > 1) return 0;
  const size_t header = offset;
  if ((size_t)columns * rows > (size - header) / 16) return 0;
  size_t records = (size_t)columns * rows;
  size_t scan = header;
  for (size_t i = 0; i < records; ++i) {
    uint32_t width, text_length;
    if (!snapshot_u32(data, size, &scan, &width)
        || !snapshot_u32(data, size, &scan, &text_length)
        || scan > size || size - scan < 8 || text_length > size - scan - 8)
      return 0;
    scan += 8;
    if (!snapshot_validate_text(&data[scan], text_length, width)) return 0;
    scan += text_length;
  }
  if (scan != size) return 0;

  terminal->replaying = 1;
  /* The snapshot replaces the screen and the modes, not the lines above the
   * screen: a view or a service that was just given a terminal's history
   * (terminalkit_history_copy) keeps it as scrollback. So this is a hard reset
   * without libtsm's tsm_screen_clear_sb. */
  tsm_vte_reset(terminal->vte);
  terminal->name[0] = 0;
  tsm_screen_erase_screen(terminal->screen, false);
  tsm_screen_move_to(terminal->screen, 0, 0);
  if (columns != (uint32_t)terminal->columns || rows != (uint32_t)terminal->rows) {
    if (tsm_screen_resize(terminal->screen, columns, rows)) {
      terminal->replaying = 0;
      return 0;
    }
    terminal->columns = (int)columns;
    terminal->rows = (int)rows;
  }
  tsm_screen_set_max_sb(terminal->screen, (unsigned int)terminal->scrollback_limit);
  if (alternate) snapshot_feed_mode(terminal, "\x1b[?1049h", 8);
  if (cursor_keys) snapshot_feed_mode(terminal, "\x1b[?1h", 5);
  if (keypad) snapshot_feed_mode(terminal, "\x1b=", 2);
  if (mouse_tracking) {
    static const char* tracking[] = {"", "\x1b[?9h", "\x1b[?1000h",
      "\x1b[?1002h", "\x1b[?1003h"};
    snapshot_feed_mode(terminal, tracking[mouse_tracking], strlen(tracking[mouse_tracking]));
  }
  if (mouse_encoding) snapshot_feed_mode(terminal, "\x1b[?1006h", 8);
  if (paste) snapshot_feed_mode(terminal, "\x1b[?2004h", 8);
  if (focus) snapshot_feed_mode(terminal, "\x1b[?1004h", 8);
  if (synchronized) snapshot_feed_mode(terminal, "\x1b[?2026h", 8);
  if (win32_input) snapshot_feed_mode(terminal, "\x1b[?9001h", 9);
  if (keyboard_flags) {
    char seq[16];
    int len = snprintf(seq, sizeof(seq), "\x1b[>%uu", keyboard_flags);
    if (len > 0 && (size_t)len < sizeof(seq))
      snapshot_feed_mode(terminal, seq, (size_t)len);
  }

  tsm_screen_erase_screen(terminal->screen, false);
  offset = header;
  for (size_t i = 0; i < records; ++i) {
    uint32_t width, text_length;
    snapshot_u32(data, size, &offset, &width);
    snapshot_u32(data, size, &offset, &text_length);
    uint64_t style = (uint64_t)read_u32(&data[offset])
      | ((uint64_t)read_u32(&data[offset + 4]) << 32);
    offset += 8;
    struct tsm_screen_attr attr = snapshot_attr(style);
    /* Version 1 stores rendered cells, including the cursor's temporary
     * inversion. Restore content attributes; libtsm will paint the cursor. */
    unsigned int painted_cursor = cursor_column < columns ? cursor_column : columns - 1;
    if (cursor_mode != 1 && i / columns == cursor_row && i % columns == painted_cursor)
      attr.inverse = !attr.inverse;
    size_t text_end = offset + text_length;
    if (width > 0) {
      unsigned int column = (unsigned int)(i % columns);
      unsigned int row = (unsigned int)(i / columns);
      tsm_screen_move_to(terminal->screen, column, row);
      while (offset < text_end) {
        uint32_t codepoint;
        if (!snapshot_codepoint(data, text_end, &offset, &codepoint)) {
          terminal->replaying = 0;
          return 0;
        }
        tsm_screen_write(terminal->screen, codepoint, &attr);
      }
    }
    offset = text_end;
  }
  if (cursor_mode == 1) tsm_screen_set_flags(terminal->screen, TSM_SCREEN_HIDE_CURSOR);
  else if (cursor_mode == 2) tsm_screen_set_cursor_style(terminal->screen,
      TSM_SCREEN_CURSOR_BLOCK_BLINK);
  else tsm_screen_set_cursor_style(terminal->screen, TSM_SCREEN_CURSOR_BLOCK_STEADY);
  tsm_screen_move_to(terminal->screen, cursor_column, cursor_row);
  terminal->replaying = 0;
  return 1;
}

void terminal_emulator_resize(terminal_emulator_t* emulator,
    int columns, int rows) {
  terminal_t* terminal = (terminal_t*)emulator;
  if (!terminal || terminal->closed || columns <= 0 || rows <= 0)
    return;
  if (terminal->columns == columns && terminal->rows == rows)
    return;
  if (tsm_screen_resize(terminal->screen, (unsigned int)columns,
      (unsigned int)rows))
    return;
  terminal->columns = columns;
  terminal->rows = rows;
  if (!terminal->replaying)
    history_append_resize(&terminal->history, columns, rows);
}

int terminal_emulator_close(terminal_emulator_t* emulator) {
  terminal_t* terminal = (terminal_t*)emulator;
  if (!terminal || terminal->closed)
    return 0;
  terminal->closed = 1;
  tsm_vte_unref(terminal->vte);
  tsm_screen_unref(terminal->screen);
  terminal->vte = NULL;
  terminal->screen = NULL;
  return 0;
}

int terminal_emulator_is_closed(terminal_emulator_t* emulator) {
  terminal_t* terminal = (terminal_t*)emulator;
  return !terminal || terminal->closed;
}

void terminal_emulator_clear_scrollback(terminal_emulator_t* emulator) {
  terminal_t* terminal = (terminal_t*)emulator;
  if (!terminal || terminal->closed)
    return;
  tsm_screen_clear_sb(terminal->screen);
  if (!terminal->replaying)
    history_append(&terminal->history, TERMINAL_HISTORY_CLEAR_SCROLLBACK,
      NULL, 0);
}

void terminal_emulator_clear(terminal_emulator_t* emulator) {
  terminal_t* terminal = (terminal_t*)emulator;
  if (!terminal || terminal->closed)
    return;
  terminal_emulator_clear_internal(terminal);
  if (!terminal->replaying)
    history_append(&terminal->history, TERMINAL_HISTORY_CLEAR, NULL, 0);
}

void terminal_emulator_reset(terminal_emulator_t* emulator) {
  terminal_t* terminal = (terminal_t*)emulator;
  if (!terminal || terminal->closed)
    return;
  terminal_emulator_reset_internal(terminal);
  if (!terminal->replaying)
    history_append(&terminal->history, TERMINAL_HISTORY_RESET, NULL, 0);
}

void terminal_emulator_dimensions(terminal_emulator_t* emulator,
    int* columns, int* rows) {
  terminal_t* terminal = (terminal_t*)emulator;
  if (!terminal)
    return;
  if (columns) *columns = terminal->columns;
  if (rows) *rows = terminal->rows;
}

int terminal_emulator_cursor(terminal_emulator_t* emulator, int* column,
    int* row, int* mode) {
  terminal_t* terminal = (terminal_t*)emulator;
  if (!terminal || terminal->closed)
    return 0;
  if (column) *column = (int)tsm_screen_get_cursor_x(terminal->screen);
  if (row) *row = (int)tsm_screen_get_cursor_y(terminal->screen);
  if (mode) {
    unsigned int flags = tsm_screen_get_flags(terminal->screen);
    if (flags & TSM_SCREEN_HIDE_CURSOR)
      *mode = TERMINAL_EMULATOR_CURSOR_HIDDEN;
    else {
      enum tsm_screen_cursor_style style =
        tsm_screen_get_cursor_style(terminal->screen);
      *mode = style == TSM_SCREEN_CURSOR_DEFAULT
        || style == TSM_SCREEN_CURSOR_BLOCK_STEADY
        ? TERMINAL_EMULATOR_CURSOR_SOLID
        : TERMINAL_EMULATOR_CURSOR_BLINKING;
    }
  }
  return 1;
}

void terminal_emulator_modes(terminal_emulator_t* emulator,
    int* cursor_keys_mode, int* keypad_keys_mode, int* mouse_tracking_mode,
    int* mouse_encoding, int* paste_mode, int* reporting_focus) {
  terminal_t* terminal = (terminal_t*)emulator;
  if (!terminal || terminal->closed)
    return;
  unsigned int flags = tsm_vte_get_flags(terminal->vte);
  unsigned int mouse_mode = tsm_vte_get_mouse_mode(terminal->vte);
  unsigned int mouse_event = tsm_vte_get_mouse_event(terminal->vte);
  unsigned int mouse_tracking = tsm_vte_get_mouse_tracking(terminal->vte);
  if (cursor_keys_mode)
    *cursor_keys_mode = flags & TSM_VTE_FLAG_CURSOR_KEY_MODE
      ? TERMINAL_EMULATOR_KEYS_APPLICATION : TERMINAL_EMULATOR_KEYS_NORMAL;
  if (keypad_keys_mode)
    *keypad_keys_mode = flags & TSM_VTE_FLAG_KEYPAD_APPLICATION_MODE
      ? TERMINAL_EMULATOR_KEYS_APPLICATION : TERMINAL_EMULATOR_KEYS_NORMAL;
  if (mouse_tracking_mode) {
    if (mouse_tracking == TSM_VTE_MOUSE_MODE_X10)
      *mouse_tracking_mode = TERMINAL_EMULATOR_MOUSE_X10;
    else if (mouse_tracking == TSM_VTE_MOUSE_MODE_VT200)
      *mouse_tracking_mode = TERMINAL_EMULATOR_MOUSE_NORMAL;
    else if (mouse_event == TSM_VTE_MOUSE_EVENT_BTN)
      *mouse_tracking_mode = TERMINAL_EMULATOR_MOUSE_BUTTON;
    else if (mouse_event == TSM_VTE_MOUSE_EVENT_ANY)
      *mouse_tracking_mode = TERMINAL_EMULATOR_MOUSE_ANY;
    else
      *mouse_tracking_mode = TERMINAL_EMULATOR_MOUSE_NONE;
  }
  if (mouse_encoding)
    *mouse_encoding = mouse_mode == TSM_VTE_MOUSE_MODE_SGR
      ? TERMINAL_EMULATOR_MOUSE_ENCODING_SGR
      : TERMINAL_EMULATOR_MOUSE_ENCODING_DEFAULT;
  if (paste_mode)
    *paste_mode = tsm_vte_get_bracketed_paste(terminal->vte)
      ? TERMINAL_EMULATOR_PASTE_BRACKETED : TERMINAL_EMULATOR_PASTE_NORMAL;
  if (reporting_focus)
    *reporting_focus = tsm_vte_get_focus_reporting(terminal->vte);
}

const char* terminal_emulator_name(terminal_emulator_t* emulator) {
  terminal_t* terminal = (terminal_t*)emulator;
  return terminal && terminal->name[0] ? terminal->name : NULL;
}

void terminal_emulator_focus(terminal_emulator_t* emulator, int focused) {
  terminal_t* terminal = (terminal_t*)emulator;
  if (terminal && !terminal->closed)
    tsm_vte_set_focus(terminal->vte, focused != 0);
}

void terminal_emulator_scrollback(terminal_emulator_t* emulator, int position,
    int* current, int* total) {
  terminal_t* terminal = (terminal_t*)emulator;
  if (!terminal || terminal->closed)
    return;
  if (position >= 0) {
    set_scrollback(terminal, (unsigned int)position);
    if (!terminal->replaying)
      history_append_u32(&terminal->history, TERMINAL_HISTORY_SCROLLBACK,
        (uint32_t)position);
  }
  if (current) *current = (int)current_scrollback(terminal);
  if (total) *total = (int)tsm_screen_sb_get_line_count(terminal->screen);
}

int terminal_emulator_for_each_line(terminal_emulator_t* emulator,
    int first_row, int last_row, terminal_emulator_line_callback callback,
    void* user_data) {
  terminal_t* terminal = (terminal_t*)emulator;
  if (!terminal || terminal->closed || !callback || first_row > last_row)
    return 0;
  terminal_draw_context_t context = {
    .terminal = terminal,
    .callback = callback,
    .user_data = user_data,
    .source_first = 0,
    .source_last = terminal->rows - 1,
    .first_row = first_row,
    .last_row = last_row,
    .last_started_row = INT_MIN,
  };
  context.pending_capacity = (size_t)terminal->columns * 40 + 1;
  context.pending_text = malloc(context.pending_capacity);
  if (!context.pending_text)
    return 0;
  /* libtsm's renderer exposes one viewport at a time. Walk the scrollback
   * from the requested starting row, then render the active screen, so the
   * public line iterator retains the backend-independent contract of
   * returning scrollback followed by visible rows. */
  unsigned int target_scrollback = first_row < 0
    ? (unsigned int)(-(long long)first_row) : 0;
  unsigned int scrollback_count =
    tsm_screen_sb_get_line_count(terminal->screen);
  if (target_scrollback > scrollback_count)
    target_scrollback = scrollback_count;

  while (target_scrollback > 0) {
    unsigned int visible_scrollback = target_scrollback;
    if (visible_scrollback > (unsigned int)terminal->rows)
      visible_scrollback = (unsigned int)terminal->rows;
    context.scrollback = target_scrollback;
    context.source_first = 0;
    context.source_last = (int)visible_scrollback - 1;
    tsm_screen_draw_scrollback(terminal->screen, target_scrollback,
      draw_cell, &context);
    target_scrollback -= visible_scrollback;
  }

  context.scrollback = 0;
  context.source_first = 0;
  context.source_last = terminal->rows - 1;
  tsm_screen_draw_scrollback(terminal->screen, 0, draw_cell, &context);
  flush_pending_line(&context);
  free(context.pending_text);
  int rows = last_row - first_row + 1;
  return context.emitted < rows ? context.emitted : rows;
}

int terminal_emulator_for_each_history_line(terminal_emulator_t* emulator,
    int first_row, int last_row, terminal_emulator_line_callback callback, void* user_data) {
  terminal_t* terminal = (terminal_t*)emulator;
  if (!terminal || terminal->closed) return 0;
  unsigned int flags = tsm_screen_get_flags(terminal->screen);
  tsm_screen_set_flags(terminal->screen, TSM_SCREEN_HIDE_CURSOR);
  int result = terminal_emulator_for_each_line(emulator, first_row, last_row, callback, user_data);
  if (!(flags & TSM_SCREEN_HIDE_CURSOR)) tsm_screen_reset_flags(terminal->screen, TSM_SCREEN_HIDE_CURSOR);
  return result;
}

int terminal_emulator_selection(terminal_emulator_t* emulator,
    unsigned int column, unsigned int row, int operation) {
  terminal_t* terminal = (terminal_t*)emulator;
  if (!terminal || terminal->closed || operation < 0 || operation > 5) return -1;
  if (operation == 0) {
    tsm_screen_selection_reset(terminal->screen);
    return 0;
  }
  if (column >= (unsigned int)terminal->columns || row >= (unsigned int)terminal->rows) return -1;
  if (operation == 1) tsm_screen_selection_start(terminal->screen, column, row);
  else if (operation == 2) tsm_screen_selection_target(terminal->screen, column, row);
  else if (operation == 3) tsm_screen_selection_word(terminal->screen, column, row);
  else if (operation == 4) tsm_screen_selection_line(terminal->screen, column, row);
  else tsm_screen_selection_extend(terminal->screen, column, row);
  return 0;
}

int terminal_emulator_selection_copy(terminal_emulator_t* emulator, char* buffer,
    size_t capacity, size_t* written) {
  terminal_t* terminal = (terminal_t*)emulator;
  if (!terminal || terminal->closed) return -1;
  return tsm_screen_selection_copy_into(terminal->screen, buffer, capacity, written);
}

int terminal_emulator_synchronized_output_generation(terminal_emulator_t* emulator) {
  terminal_t* terminal = (terminal_t*)emulator;
  return terminal && !terminal->closed
    ? (int)tsm_vte_get_synchronized_output_generation(terminal->vte) : 0;
}

int terminal_emulator_synchronized_output(terminal_emulator_t* emulator) {
  terminal_t* terminal = (terminal_t*)emulator;
  return terminal && !terminal->closed
    && tsm_vte_get_synchronized_output(terminal->vte);
}

int terminal_emulator_win32_input_mode(terminal_emulator_t* emulator) {
  terminal_t* terminal = (terminal_t*)emulator;
  return terminal && !terminal->closed
    && tsm_vte_get_win32_input_mode(terminal->vte);
}

int terminal_emulator_keyboard_flags(terminal_emulator_t* emulator) {
  terminal_t* terminal = (terminal_t*)emulator;
  return terminal && !terminal->closed
    ? (int)tsm_vte_get_keyboard_flags(terminal->vte) : 0;
}

int terminal_emulator_alternate_screen(terminal_emulator_t* emulator) {
  terminal_t* terminal = (terminal_t*)emulator;
  return terminal && !terminal->closed
    && (tsm_screen_get_flags(terminal->screen) & TSM_SCREEN_ALTERNATE) != 0;
}

uint64_t terminal_emulator_row_id(terminal_emulator_t* emulator, int row) {
  terminal_t* terminal = (terminal_t*)emulator;
  if (!terminal || terminal->closed || row < 0)
    return 0;
  int limit = terminal->rows + (current_scrollback(terminal) > 0 ? 1 : 0);
  if (row >= limit)
    return 0;
  return tsm_screen_get_row_id(terminal->screen, (unsigned int)row);
}

typedef struct terminal_cell_context {
  terminal_t* terminal;
  terminal_emulator_cell_callback callback;
  void* user_data;
  int failed;
} terminal_cell_context_t;

static int emit_cell(struct tsm_screen* screen, uint64_t id,
    const uint32_t* chars, size_t length, unsigned int width,
    unsigned int posx, unsigned int posy, const struct tsm_screen_attr* attr,
    tsm_age_t age, void* user_data) {
  (void)screen; (void)id; (void)age;
  terminal_cell_context_t* context = (terminal_cell_context_t*)user_data;
  char stack_text[64];
  char* text = stack_text;
  if (length > sizeof(stack_text) / 4) {
    if (length > INT_MAX / 4) {
      context->failed = 1;
      return 1;
    }
    text = malloc(length * 4);
    if (!text) {
      context->failed = 1;
      return 1;
    }
  }
  size_t used = 0;
  for (size_t i = 0; i < length; ++i)
    used += tsm_ucs4_to_utf8(chars[i], text + used);
  context->callback((int)posy, (int)posx, (int)width,
    style_from_attr(context->terminal, attr), text, (int)used,
    context->user_data);
  if (text != stack_text)
    free(text);
  return 0;
}

int terminal_emulator_for_each_cell(terminal_emulator_t* emulator,
    terminal_emulator_cell_callback callback, void* user_data) {
  terminal_t* terminal = (terminal_t*)emulator;
  if (!terminal || terminal->closed || !callback)
    return 0;
  terminal_cell_context_t context = { terminal, callback, user_data, 0 };
  tsm_screen_draw_with_peek(terminal->screen, 1, emit_cell, &context);
  return !context.failed;
}

static uint32_t terminal_keyboard_keysym(const char* key_name) {
  size_t length;
  if (!key_name)
    return TERMINAL_KEYSYM_NO_SYMBOL;
  length = strlen(key_name);
  if (length == 1) {
    if (key_name[0] >= 'A' && key_name[0] <= 'Z')
      return (uint32_t)(key_name[0] - 'A' + 'a');
    return (uint32_t)(unsigned char)key_name[0];
  }
  if (strcmp(key_name, "keypad enter") == 0)
    return TERMINAL_KEYSYM_KP_ENTER;
  if (strcmp(key_name, "keypad tab") == 0)
    return TERMINAL_KEYSYM_KP_TAB;
  if (strcmp(key_name, "pageup") == 0)
    return TERMINAL_KEYSYM_PAGE_UP;
  if (strcmp(key_name, "pagedown") == 0)
    return TERMINAL_KEYSYM_PAGE_DOWN;
  if (strcmp(key_name, "backspace") == 0)
    return TERMINAL_KEYSYM_BACKSPACE;
  if (strcmp(key_name, "insert") == 0)
    return TERMINAL_KEYSYM_INSERT;
  if (strcmp(key_name, "delete") == 0)
    return TERMINAL_KEYSYM_DELETE;
  if (strcmp(key_name, "return") == 0 || strcmp(key_name, "enter") == 0)
    return TERMINAL_KEYSYM_RETURN;
  if (strcmp(key_name, "tab") == 0)
    return TERMINAL_KEYSYM_TAB;
  if (strcmp(key_name, "up") == 0)
    return TERMINAL_KEYSYM_UP;
  if (strcmp(key_name, "down") == 0)
    return TERMINAL_KEYSYM_DOWN;
  if (strcmp(key_name, "left") == 0)
    return TERMINAL_KEYSYM_LEFT;
  if (strcmp(key_name, "right") == 0)
    return TERMINAL_KEYSYM_RIGHT;
  if (strcmp(key_name, "home") == 0)
    return TERMINAL_KEYSYM_HOME;
  if (strcmp(key_name, "end") == 0)
    return TERMINAL_KEYSYM_END;
  if (strcmp(key_name, "escape") == 0)
    return TERMINAL_KEYSYM_ESCAPE;
  if (strcmp(key_name, "f1") == 0) return TERMINAL_KEYSYM_F1;
  if (strcmp(key_name, "f2") == 0) return TERMINAL_KEYSYM_F2;
  if (strcmp(key_name, "f3") == 0) return TERMINAL_KEYSYM_F3;
  if (strcmp(key_name, "f4") == 0) return TERMINAL_KEYSYM_F4;
  if (strcmp(key_name, "f5") == 0) return TERMINAL_KEYSYM_F5;
  if (strcmp(key_name, "f6") == 0) return TERMINAL_KEYSYM_F6;
  if (strcmp(key_name, "f7") == 0) return TERMINAL_KEYSYM_F7;
  if (strcmp(key_name, "f8") == 0) return TERMINAL_KEYSYM_F8;
  if (strcmp(key_name, "f9") == 0) return TERMINAL_KEYSYM_F9;
  if (strcmp(key_name, "f10") == 0) return TERMINAL_KEYSYM_F10;
  if (strcmp(key_name, "f11") == 0) return TERMINAL_KEYSYM_F11;
  if (strcmp(key_name, "f12") == 0) return TERMINAL_KEYSYM_F12;
  return TERMINAL_KEYSYM_NO_SYMBOL;
}

int terminal_emulator_keyboard(terminal_emulator_t* emulator,
    const char* key_name, unsigned int modifiers, uint32_t unicode) {
  terminal_t* terminal = (terminal_t*)emulator;
  uint32_t keysym;
  if (!terminal || terminal->closed)
    return 0;
  /* The Lua terminal keymap retains the existing configurable legacy
   * sequences when Kitty keyboard mode is not active. */
  if (!tsm_vte_get_keyboard_flags(terminal->vte))
    return 0;
  keysym = terminal_keyboard_keysym(key_name);
  if (keysym == TERMINAL_KEYSYM_NO_SYMBOL)
    return 0;
  return tsm_vte_handle_keyboard(terminal->vte, keysym, keysym, modifiers,
    unicode);
}

int terminal_emulator_mouse(terminal_emulator_t* emulator,
    unsigned int cell_x, unsigned int cell_y, unsigned int button,
    unsigned int event, unsigned char modifiers) {
  terminal_t* terminal = (terminal_t*)emulator;
  if (!terminal || terminal->closed)
    return 0;
  if (button == 64)
    button = TSM_MOUSE_BUTTON_WHEEL_UP;
  else if (button == 65)
    button = TSM_MOUSE_BUTTON_WHEEL_DOWN;
  return tsm_vte_handle_mouse(terminal->vte, cell_x, cell_y, 0, 0,
    button, event, modifiers);
}
