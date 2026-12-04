#include "CGtkShim.h"

typedef struct {
    GtkWidget parent;
    GtkWidget *box;
} ToasttyTranscriptLayout;

typedef GtkWidgetClass ToasttyTranscriptLayoutClass;

G_DEFINE_TYPE(ToasttyTranscriptLayout, toastty_transcript_layout, GTK_TYPE_WIDGET)

static GtkSizeRequestMode transcript_request_mode(GtkWidget *widget) {
    (void)widget;
    return GTK_SIZE_REQUEST_HEIGHT_FOR_WIDTH;
}

static void transcript_measure(GtkWidget *widget, GtkOrientation orientation, int for_size,
                               int *minimum, int *natural, int *minimum_baseline, int *natural_baseline) {
    GtkWidget *box = ((ToasttyTranscriptLayout *)widget)->box;
    // GTK 4.14 can report a shorter height for the box through GtkWidget's
    // size request than its layout manager uses when placing the wrapped rows.
    // Measure with the same manager and width that will place the rows.
    gtk_layout_manager_measure(gtk_widget_get_layout_manager(box), box, orientation, for_size,
                               minimum, natural, minimum_baseline, natural_baseline);
}

static void transcript_allocate(GtkWidget *widget, int width, int height, int baseline) {
    gtk_widget_allocate(((ToasttyTranscriptLayout *)widget)->box, width, height, baseline, NULL);
}

static void transcript_snapshot(GtkWidget *widget, GtkSnapshot *snapshot) {
    gtk_widget_snapshot_child(widget, ((ToasttyTranscriptLayout *)widget)->box, snapshot);
}

static void transcript_dispose(GObject *object) {
    ToasttyTranscriptLayout *layout = (ToasttyTranscriptLayout *)object;
    g_clear_pointer(&layout->box, gtk_widget_unparent);
    G_OBJECT_CLASS(toastty_transcript_layout_parent_class)->dispose(object);
}

static void toastty_transcript_layout_class_init(ToasttyTranscriptLayoutClass *klass) {
    klass->get_request_mode = transcript_request_mode;
    klass->measure = transcript_measure;
    klass->size_allocate = transcript_allocate;
    klass->snapshot = transcript_snapshot;
    G_OBJECT_CLASS(klass)->dispose = transcript_dispose;
}

static void toastty_transcript_layout_init(ToasttyTranscriptLayout *self) {
    (void)self;
}

GtkWidget *toastty_transcript_layout_new(GtkWidget *box) {
    g_return_val_if_fail(GTK_IS_BOX(box), NULL);
    g_return_val_if_fail(gtk_widget_get_parent(box) == NULL, NULL);
    ToasttyTranscriptLayout *layout = g_object_new(toastty_transcript_layout_get_type(), NULL);
    layout->box = box;
    gtk_widget_set_parent(box, GTK_WIDGET(layout));
    return GTK_WIDGET(layout);
}
