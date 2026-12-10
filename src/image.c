/* See image.h. */
#include "image.h"

#include <librsvg/rsvg.h>
#include <gdk-pixbuf/gdk-pixbuf.h>
#include <cairo.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* Cairo's ARGB32 (premultiplied, native endian) to straight RGBA. */
static uint8_t *from_cairo(cairo_surface_t *s, int w, int h) {
	cairo_surface_flush(s);
	const unsigned char *src = cairo_image_surface_get_data(s);
	int stride = cairo_image_surface_get_stride(s);
	uint8_t *out = malloc((size_t)w * h * 4);
	if (!out) return NULL;
	for (int y = 0; y < h; y++) {
		const uint32_t *row = (const uint32_t *)(src + (size_t)y * stride);
		uint8_t *d = out + (size_t)y * w * 4;
		for (int x = 0; x < w; x++) {
			uint32_t p = row[x];
			uint8_t a = p >> 24, r = p >> 16, g = p >> 8, b = p;
			if (a != 0 && a != 255) {
				r = (r * 255 + a / 2) / a;
				g = (g * 255 + a / 2) / a;
				b = (b * 255 + a / 2) / a;
			}
			d[x * 4 + 0] = r;
			d[x * 4 + 1] = g;
			d[x * 4 + 2] = b;
			d[x * 4 + 3] = a;
		}
	}
	return out;
}

static uint8_t *render_handle(RsvgHandle *handle, int width, int height) {
	if (!handle) return NULL;
	cairo_surface_t *s = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, width, height);
	cairo_t *cr = cairo_create(s);
	RsvgRectangle viewport = {0, 0, width, height};
	GError *err = NULL;
	uint8_t *out = NULL;
	if (rsvg_handle_render_document(handle, cr, &viewport, &err)) out = from_cairo(s, width, height);
	if (err) g_error_free(err);
	cairo_destroy(cr);
	cairo_surface_destroy(s);
	g_object_unref(handle);
	return out;
}

uint8_t *fm_svg_render(const char *data, size_t len, int width, int height) {
	GError *err = NULL;
	RsvgHandle *h = rsvg_handle_new_from_data((const guint8 *)data, len, &err);
	if (err) g_error_free(err);
	return render_handle(h, width, height);
}

uint8_t *fm_svg_render_file(const char *path, int width, int height) {
	GError *err = NULL;
	RsvgHandle *h = rsvg_handle_new_from_file(path, &err);
	if (err) g_error_free(err);
	return render_handle(h, width, height);
}

uint8_t *fm_image_load_scaled(const char *path, int max_w, int max_h, int *w, int *h) {
	int fw = 0, fh = 0;
	if (!gdk_pixbuf_get_file_info(path, &fw, &fh) || fw <= 0 || fh <= 0) return NULL;
	double k = (double)max_w / fw;
	if ((double)max_h / fh < k) k = (double)max_h / fh;
	if (k > 1) k = 1;
	int tw = (int)(fw * k + 0.5), th = (int)(fh * k + 0.5);
	if (tw < 1) tw = 1;
	if (th < 1) th = 1;
	GError *err = NULL;
	GdkPixbuf *pb = gdk_pixbuf_new_from_file_at_scale(path, tw, th, TRUE, &err);
	if (err) g_error_free(err);
	if (!pb) return NULL;
	GdkPixbuf *turned = gdk_pixbuf_apply_embedded_orientation(pb);
	g_object_unref(pb);
	if (!turned) return NULL;
	int pw = gdk_pixbuf_get_width(turned), ph = gdk_pixbuf_get_height(turned);
	int n = gdk_pixbuf_get_n_channels(turned), stride = gdk_pixbuf_get_rowstride(turned);
	int alpha = gdk_pixbuf_get_has_alpha(turned);
	const guchar *px = gdk_pixbuf_read_pixels(turned);
	uint8_t *out = malloc((size_t)pw * ph * 4);
	if (out) {
		for (int y = 0; y < ph; y++)
			for (int x = 0; x < pw; x++) {
				const guchar *s = px + (size_t)y * stride + (size_t)x * n;
				uint8_t *d = out + ((size_t)y * pw + x) * 4;
				d[0] = s[0];
				d[1] = s[1];
				d[2] = s[2];
				d[3] = alpha ? s[3] : 255;
			}
		*w = pw;
		*h = ph;
	}
	g_object_unref(turned);
	return out;
}

int fm_thumbnail_save(const char *path, const uint8_t *rgba, int w, int h, const char *uri, long long mtime) {
	GdkPixbuf *pb = gdk_pixbuf_new_from_data(rgba, GDK_COLORSPACE_RGB, TRUE, 8, w, h, w * 4, NULL, NULL);
	if (!pb) return -1;
	char tmp[4096], mt[32];
	snprintf(tmp, sizeof tmp, "%s.%d.tmp", path, (int)getpid());
	snprintf(mt, sizeof mt, "%lld", mtime);
	GError *err = NULL;
	gboolean ok = gdk_pixbuf_save(pb, tmp, "png", &err, "tEXt::Thumb::URI", uri, "tEXt::Thumb::MTime", mt, NULL);
	if (err) g_error_free(err);
	g_object_unref(pb);
	if (!ok || rename(tmp, path) != 0) {
		unlink(tmp);
		return -1;
	}
	return 0;
}
