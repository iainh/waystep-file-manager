/* Icons and thumbnails through librsvg and gdk-pixbuf, kept in C so the
 * glib and cairo headers stay out of Zig's translation. Every image is
 * RGBA with straight (unpremultiplied) alpha, rows packed, allocated
 * with malloc; free it with free(). */
#ifndef WAYSTEP_FM_IMAGE_H
#define WAYSTEP_FM_IMAGE_H

#include <stddef.h>
#include <stdint.h>

/* An SVG document drawn to fit width x height, centred. NULL on error. */
uint8_t *fm_svg_render(const char *data, size_t len, int width, int height);
uint8_t *fm_svg_render_file(const char *path, int width, int height);

/* Any picture gdk-pixbuf reads, turned as its EXIF orientation says and
 * scaled down to fit max_w x max_h (never up). Sets *w and *h. */
uint8_t *fm_image_load_scaled(const char *path, int max_w, int max_h, int *w, int *h);

/* Saves an image as a PNG thumbnail with the freedesktop thumbnail keys,
 * through a temporary file renamed into place. 0 on success. */
int fm_thumbnail_save(const char *path, const uint8_t *rgba, int w, int h, const char *uri, long long mtime);

#endif
