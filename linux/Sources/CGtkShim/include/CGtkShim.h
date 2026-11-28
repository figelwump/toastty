// Small C helpers for GObject/GTK macros that Swift cannot import.
#pragma once
#include <gtk/gtk.h>
#include <adwaita.h>

G_BEGIN_DECLS

// Fundamental GTypes (G_TYPE_* are macros built from G_TYPE_MAKE_FUNDAMENTAL).
GType toastty_g_type_none(void);
GType toastty_g_type_boolean(void);
GType toastty_g_type_int(void);
GType toastty_g_type_uint(void);
GType toastty_g_type_int64(void);
GType toastty_g_type_double(void);
GType toastty_g_type_string(void);
GType toastty_g_type_object(void);

// G_TYPE_CHECK_INSTANCE_TYPE: TRUE when `instance` is a GTypeInstance of `type`
// or a subtype. NULL-safe.
gboolean toastty_instance_is_a(gpointer instance, GType type);

// G_OBJECT_TYPE_NAME for diagnostics. NULL-safe.
const char *toastty_object_type_name(gpointer instance);

// g_signal_connect_data with an untyped handler pointer. `handler` must be a
// C function whose signature matches the signal (G_CALLBACK cast in C).
gulong toastty_signal_connect(gpointer instance,
                              const char *detailed_signal,
                              void *handler,
                              gpointer data,
                              GClosureNotify destroy_data,
                              gboolean after);

// GTK_INVALID_LIST_POSITION.
guint toastty_invalid_list_position(void);

// Runs a measure + allocate pass over a window's content at width x height
// (<= 0 keeps the current size). Headless Broadway with no viewer attached
// never ticks the frame clock after the first frame, so automation lays out
// explicitly before reading geometry or taking screenshots.
void toastty_window_force_layout(GtkWindow *window, int width, int height);

// Wraps an unparented GtkBox so GTK 4.14 scrolls to the end of wrapped rows.
GtkWidget *toastty_transcript_layout_new(GtkWidget *box);

// Snapshots `widget` (for a GtkWindow: its child tree, without CSD shadow)
// over `background` (may be NULL), renders with a Cairo GskRenderer so it
// works under Broadway with no viewer attached, and writes a PNG. Returns
// FALSE and sets `error` when the widget is unmapped/unallocated or the
// write fails.
gboolean toastty_widget_write_png(GtkWidget *widget, const char *path, const GdkRGBA *background, GError **error);

// GdkContentProvider holding a UTF-8 string (gdk_content_provider_new_typed
// is variadic).
GdkContentProvider *toastty_content_provider_new_string(const char *value);

// String payload of a GValue, or NULL when it does not hold a string.
const char *toastty_value_get_string(const GValue *value);

// g_signal_emit_by_name for a signal with no arguments and no return value
// (g_signal_emit_by_name is variadic). Automation uses it to emit what a
// user gesture would, e.g. AdwEntryRow "apply".
void toastty_signal_emit_void(gpointer instance, const char *signal_name);

// A spinner whose angle follows the frame clock's time, so one recreated by
// a row rebuild keeps turning from where the old one was (GtkSpinner starts
// again at 0°). CSS node "spinner", class "clock-spinner". ClockSpinner.c.
GtkWidget *toastty_clock_spinner_new(void);

// Keep the newer Adwaita widgets on recent distributions and use their GTK /
// Adwaita 1.5 equivalents on Ubuntu 24.04.
GtkWidget *toastty_adw_button_row_new(const char *title, const char *icon_name);
GtkWidget *toastty_adw_spinner_new(void);
GtkWidget *toastty_shortcut_label_new(const char *accelerator);
GtkWidget *toastty_shortcuts_dialog_new(void);
gpointer toastty_shortcuts_dialog_add_section(GtkWidget *dialog, const char *title);
void toastty_shortcuts_section_add(gpointer section, const char *title, const char *accelerator);
void toastty_shortcuts_dialog_present(GtkWidget *dialog, GtkWidget *parent);
const char *toastty_adw_accent_name(void);

G_END_DECLS
