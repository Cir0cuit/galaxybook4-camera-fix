// SPDX-License-Identifier: GPL-2.0-only
/*
 * Helper for the picture processing of libcamera on the Intel graphics. The
 * service file of WirePlumber loads it with LD_PRELOAD, in front of the OpenGL ES
 * library that libcamera calls.
 *
 *  - The graphics writes a picture to memory without telling the processor.
 *    An application then reads parts of an older picture that are still in the
 *    processor cache, seen as streaks where something moves. Remove a finished
 *    picture from the cache before libcamera hands it on.
 *  - In sizes with another aspect ratio than the sensor, libcamera cuts the
 *    picture off on one side. Cut both sides evenly instead.
 *
 * Everything that does not look as expected is passed on unchanged, so that a
 * libcamera that works differently is not disturbed.
 */

#define _GNU_SOURCE
#include <cpuid.h>
#include <dlfcn.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

/* What is needed from the EGL and OpenGL ES headers, so that they do not have to
 * be installed. */
typedef unsigned int GLenum, GLuint;
typedef int GLint, GLsizei;
typedef unsigned char GLboolean;
typedef float GLfloat;
typedef int32_t EGLint;
typedef unsigned int EGLenum;
typedef void *EGLDisplay, *EGLContext, *EGLClientBuffer, *EGLImageKHR;
typedef void (*function_t)(void);
typedef EGLImageKHR (*create_image_t)(EGLDisplay, EGLContext, EGLenum, EGLClientBuffer,
				      const EGLint *);

#define EGL_NONE				0x3038
#define EGL_HEIGHT				0x3056
#define EGL_WIDTH				0x3057
#define EGL_LINUX_DMA_BUF_EXT			0x3270
#define EGL_LINUX_DRM_FOURCC_EXT		0x3271
#define EGL_DMA_BUF_PLANE0_FD_EXT		0x3272
#define EGL_DMA_BUF_PLANE0_OFFSET_EXT		0x3273
#define EGL_DMA_BUF_PLANE0_PITCH_EXT		0x3274

function_t eglGetProcAddress(const char *name);
void glFramebufferTexture2D(GLenum framebuffer, GLenum attachment, GLenum kind,
			    GLuint texture, GLint level);
void glDeleteTextures(GLsizei count, const GLuint *textures);
void glViewport(GLint x, GLint y, GLsizei width, GLsizei height);
void glUniformMatrix4fv(GLint location, GLsizei count, GLboolean transpose,
			const GLfloat *m);
void glFinish(void);

#define API __attribute__((visibility("default")))
#define FOURCC_AR24 0x34325241	/* DRM_FORMAT_ARGB8888, used for the output only */
#define MAX_PICTURES 32

struct picture {
	GLuint texture;		/* 0: free */
	void *map;
	size_t size;
	int width, height;
};

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static struct picture pictures[MAX_PICTURES];
static struct picture created;	/* has an EGL image, but no texture yet */
static struct picture *target;	/* the picture that is being drawn */
static create_image_t real_create_image;
/* The matrix of libcamera, until the size of the sensor picture is known. */
static __thread int scaled;
static __thread GLint scale_location;
static __thread GLfloat scale_matrix[16];

/* The library is loaded by libcamera's plugin, out of reach of RTLD_NEXT. */
static void *real(const char *library, const char *name)
{
	void *handle = dlopen(library, RTLD_LAZY | RTLD_LOCAL);
	void *function = handle ? dlsym(handle, name) : NULL;

	if (!function)
		abort();	/* the caller was linked against this library */
	return function;
}

#define REAL(library, name) \
	static __typeof__(name) *real_##name; \
	if (!real_##name) \
		real_##name = (__typeof__(name) *)real(library, #name)
#define GLES "libGLESv2.so.2"

__attribute__((target("clflushopt")))
static void flush_opt(const char *p, size_t size)
{
	for (size_t i = 0; i < size; i += 64)
		__builtin_ia32_clflushopt(p + i);
}

static void flush_cache(const char *p, size_t size)
{
	static int opt = -1;
	unsigned int a, b = 0, c, d;

	if (opt < 0)
		opt = __get_cpuid_count(7, 0, &a, &b, &c, &d) && (b & bit_CLFLUSHOPT);
	__builtin_ia32_mfence();
	if (opt)
		flush_opt(p, size);
	else
		for (size_t i = 0; i < size; i += 64)
			__builtin_ia32_clflush(p + i);
	__builtin_ia32_mfence();
}

static void release(struct picture *p)
{
	if (p->map)
		munmap(p->map, p->size);
	if (target == p)
		target = NULL;
	memset(p, 0, sizeof(*p));
}

static EGLImageKHR create_image(EGLDisplay display, EGLContext context,
					    EGLenum kind, EGLClientBuffer buffer,
					    const EGLint *attributes)
{
	EGLImageKHR image = real_create_image(display, context, kind, buffer, attributes);
	int fd = -1, pitch = 0, offset = 0, fourcc = 0;
	struct picture p = { 0 };

	if (!image || kind != EGL_LINUX_DMA_BUF_EXT || !attributes)
		return image;
	for (const EGLint *a = attributes; a[0] != EGL_NONE; a += 2) {
		switch (a[0]) {
		case EGL_WIDTH: p.width = a[1]; break;
		case EGL_HEIGHT: p.height = a[1]; break;
		case EGL_LINUX_DRM_FOURCC_EXT: fourcc = a[1]; break;
		case EGL_DMA_BUF_PLANE0_FD_EXT: fd = a[1]; break;
		case EGL_DMA_BUF_PLANE0_OFFSET_EXT: offset = a[1]; break;
		case EGL_DMA_BUF_PLANE0_PITCH_EXT: pitch = a[1]; break;
		}
	}
	if (fourcc != FOURCC_AR24 || fd < 0 || offset || pitch <= 0 || p.height <= 0)
		return image;

	p.size = (size_t)pitch * p.height;
	p.map = mmap(NULL, p.size, PROT_READ, MAP_SHARED, fd, 0);
	if (p.map == MAP_FAILED)
		p.map = NULL;
	pthread_mutex_lock(&lock);
	release(&created);
	created = p;
	pthread_mutex_unlock(&lock);
	return image;
}

API function_t eglGetProcAddress(const char *name)
{
	REAL("libEGL.so.1", eglGetProcAddress);
	function_t function = real_eglGetProcAddress(name);

	if (function && !strcmp(name, "eglCreateImageKHR")) {
		real_create_image = (create_image_t)function;
		return (function_t)create_image;
	}
	return function;
}

/* Called for a new picture and again before each time it is drawn. */
API void glFramebufferTexture2D(GLenum framebuffer, GLenum attachment,
					    GLenum kind, GLuint texture, GLint level)
{
	struct picture *found = NULL, *empty = NULL;
	REAL(GLES, glFramebufferTexture2D);

	real_glFramebufferTexture2D(framebuffer, attachment, kind, texture, level);

	pthread_mutex_lock(&lock);
	for (int i = 0; texture && i < MAX_PICTURES; i++) {
		if (pictures[i].texture == texture)
			found = &pictures[i];
		else if (!pictures[i].texture && !empty)
			empty = &pictures[i];
	}
	if (created.size && texture) {
		if (found)
			release(found);
		else
			found = empty;
		if (found) {
			*found = created;
			found->texture = texture;
			memset(&created, 0, sizeof(created));
		}
	}
	target = found;
	pthread_mutex_unlock(&lock);
}

API void glDeleteTextures(GLsizei count, const GLuint *textures)
{
	REAL(GLES, glDeleteTextures);

	pthread_mutex_lock(&lock);
	for (int n = 0; n < count; n++)
		for (int i = 0; i < MAX_PICTURES; i++)
			if (textures[n] && pictures[i].texture == textures[n])
				release(&pictures[i]);
	pthread_mutex_unlock(&lock);
	real_glDeleteTextures(count, textures);
}

/*
 * libcamera scales the picture around its corner: x and y are moved by
 * scale - 1. Move it so that the middle stays in the picture.
 */
API void glUniformMatrix4fv(GLint location, GLsizei count,
					GLboolean transpose, const GLfloat *m)
{
	REAL(GLES, glUniformMatrix4fv);

	real_glUniformMatrix4fv(location, count, transpose, m);
	scaled = count == 1 && !transpose && m && m[0] == m[5] &&
		 m[0] > 0 && m[0] <= 1 && m[12] == m[13] && m[10] == 1 && m[15] == 1 &&
		 __builtin_fabsf(m[12] - (m[0] - 1)) < 1e-4f;
	if (scaled) {
		scale_location = location;
		memcpy(scale_matrix, m, sizeof(scale_matrix));
	}
}

/* libcamera sets the size of the sensor picture after the matrix. */
API void glViewport(GLint x, GLint y, GLsizei width, GLsizei height)
{
	REAL(GLES, glViewport);
	REAL(GLES, glUniformMatrix4fv);

	real_glViewport(x, y, width, height);
	pthread_mutex_lock(&lock);
	if (scaled && target && width >= target->width && height >= target->height) {
		scale_matrix[12] = (GLfloat)target->width / width - 1;
		scale_matrix[13] = (GLfloat)target->height / height - 1;
		real_glUniformMatrix4fv(scale_location, 1, 0, scale_matrix);
	}
	scaled = 0;
	pthread_mutex_unlock(&lock);
}

/* libcamera waits here for the finished picture before it hands it on. */
API void glFinish(void)
{
	REAL(GLES, glFinish);

	real_glFinish();
	pthread_mutex_lock(&lock);
	if (target && target->map)
		flush_cache(target->map, target->size);
	pthread_mutex_unlock(&lock);
}

/* Do not load the helper into programs that WirePlumber starts. */
__attribute__((constructor))
static void init(void)
{
	unsetenv("LD_PRELOAD");
}
