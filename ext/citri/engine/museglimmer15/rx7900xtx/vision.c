// Image encoding with llama.cpp's mtmd and the model's mmproj, so that Citri
// can place image embeddings in a prompt. The text model given to mtmd is the
// vocabulary-only model that Citri::Vocab already holds.
#include "bindings.h"
#undef DEPRECATED
#include "llama.h"
#include "mtmd.h"
#include "ggml-backend.h"

#include <limits.h>
#include <ruby/thread.h>
#include <string.h>
#include <webp/decode.h>
#include <webp/demux.h>

static VALUE vision_class;
void citri_log_problems(enum ggml_log_level level, const char *text, void *data);

struct vision {
    mtmd_context *ctx;
    long width; // floats per embedding row: the text model's input width
};

static void free_vision(void *ptr) {
    struct vision *v = ptr;
    if (v->ctx) mtmd_free(v->ctx);
    xfree(ptr);
}

static const rb_data_type_t vision_type = {
    "Citri::Vision", {NULL, free_vision}, NULL, NULL, RUBY_TYPED_FREE_IMMEDIATELY
};

static struct vision *vision(VALUE value) {
    struct vision *v;
    TypedData_Get_Struct(value, struct vision, &vision_type, v);
    if (!v->ctx) rb_raise(rb_eIOError, "vision encoder is closed");
    return v;
}

// gpu and name: nil for the CPU, or the GPU to encode on, one of ggml's
// devices: its PCI address (their device_id) and its name. The name finds it
// where either side has no address (AMD's driver for Windows does not list
// VK_EXT_pci_bus_info); of equal cards, that takes ggml's first.
static VALUE vision_open(VALUE self, VALUE path, VALUE vocab, VALUE width, VALUE threads, VALUE gpu, VALUE name) {
    struct mtmd_context_params params = mtmd_context_params_default();
    params.use_gpu = !NIL_P(gpu) || !NIL_P(name);
    if (params.use_gpu) {
        const char *address = NIL_P(gpu) ? NULL : StringValueCStr(gpu), *called = NIL_P(name) ? "" : StringValueCStr(name);
        for (size_t i = 0; i < ggml_backend_dev_count() && !params.device; ++i) {
            ggml_backend_dev_t device = ggml_backend_dev_get(i);
            struct ggml_backend_dev_props props;
            ggml_backend_dev_get_props(device, &props);
            if (props.type == GGML_BACKEND_DEVICE_TYPE_GPU &&
                (address && props.device_id ? !strcmp(props.device_id, address) : !strcmp(props.description, called)))
                params.device = device;
        }
        if (!params.device) rb_raise(rb_eArgError, "ggml has no GPU at %s (%s)", address ? address : "an unknown address", called);
    }
    params.use_mmap = true;
    params.n_threads = NUM2INT(threads);
    params.print_timings = false;
    params.warmup = false;
    struct vision *v;
    VALUE result = TypedData_Make_Struct(vision_class, struct vision, &vision_type, v);
    const struct llama_model *model = citri_vocab_model(vocab);
    // a vocabulary-only model does not know its width, so the caller gives it
    v->width = NUM2LONG(width);
    v->ctx = mtmd_init_from_file(StringValueCStr(path), model, params);
    if (!v->ctx) rb_raise(rb_eIOError, "could not open the vision encoder");
    if (!mtmd_support_vision(v->ctx)) rb_raise(rb_eArgError, "the mmproj has no vision encoder");
    return result;
}

static VALUE vision_close(VALUE self, VALUE value) {
    struct vision *v;
    TypedData_Get_Struct(value, struct vision, &vision_type, v);
    if (v->ctx) mtmd_free(v->ctx);
    v->ctx = NULL;
    return Qnil;
}

// Wuffs behind stb_image's interface, as llama.cpp builds it (vendor/wuffs).
unsigned char *stbi_load_from_memory(const unsigned char *data, int size, int *width, int *height, int *channels, int wanted);
void stbi_image_free(void *pixels);

struct picture {
    int width, height;
    unsigned char *pixels;
    void (*release)(void *pixels);
};

/* RGBA to RGB in place. What is transparent shows the page behind the image:
 * white, or black when what the image shows next to it, which the page could
 * hide, is light. An image that is clear everywhere keeps its colours: some
 * programs leave the alpha channel at 0. */
static void lay_on_page(struct picture *p) {
    unsigned char *px = p->pixels;
    size_t w = p->width, n = w * p->height, edge = 0, dark = 0;
    unsigned any = 0;
    for (size_t i = 0; i < n; ++i) {
        const unsigned char *c = px + 4*i;
        any |= c[3];
        if (c[3] < 128) continue;
        size_t x = i % w;
        if (!((x && c[-1] < 128) || (x+1 < w && c[7] < 128) ||
              (i >= w && px[4*(i-w)+3] < 128) || (i+w < n && px[4*(i+w)+3] < 128))) continue;
        ++edge;
        dark += 2*c[0] + 5*c[1] + c[2] < 8*192;
    }
    unsigned page = dark*10 < edge ? 0 : 255;
    for (size_t i = 0; i < n; ++i) {
        unsigned alpha = any ? px[4*i+3] : 255;
        for (int k = 0; k < 3; ++k) px[3*i+k] = (px[4*i+k]*alpha + page*(255-alpha) + 127) / 255;
    }
}

// The first picture of an animated WebP as RGBA, for WebPFree; NULL if it is none.
static uint8_t *first_picture(const uint8_t *data, size_t size, int width, int height) {
    WebPData file = {data, size};
    WebPAnimDecoder *pictures = WebPAnimDecoderNew(&file, NULL);
    uint8_t *canvas, *pixels = NULL;
    int time;
    if (pictures && WebPAnimDecoderGetNext(pictures, &canvas, &time) && (pixels = WebPMalloc((size_t)width * height * 4)))
        memcpy(pixels, canvas, (size_t)width * height * 4);
    WebPAnimDecoderDelete(pictures);
    return pixels;
}

/* An image file's pixels as RGB, to release. mtmd's own reader has no WebP,
 * and drops the alpha channel: what is clear is then most often black. */
static struct picture read_picture(VALUE bytes) {
    StringValue(bytes);
    const unsigned char *data = (const unsigned char *)RSTRING_PTR(bytes);
    size_t size = RSTRING_LEN(bytes);
    struct picture p = {0};
    if (WebPGetInfo(data, size, &p.width, &p.height)) {
        p.pixels = WebPDecodeRGBA(data, size, &p.width, &p.height);
        if (!p.pixels) p.pixels = first_picture(data, size, p.width, p.height);
        p.release = WebPFree;
    } else if (size <= INT_MAX) {
        p.pixels = stbi_load_from_memory(data, (int)size, &p.width, &p.height, NULL, 4);
        p.release = stbi_image_free;
    }
    if (!p.pixels) rb_raise(rb_eArgError, "could not decode the image");
    lay_on_page(&p);
    return p;
}

// Returns [width, height, rgb]: what the encoder's preprocessing gets.
static VALUE vision_decode(VALUE self, VALUE bytes) {
    struct picture p = read_picture(bytes);
    VALUE rgb = rb_str_new((const char *)p.pixels, (long)p.width * p.height * 3);
    p.release(p.pixels);
    return rb_ary_new_from_args(3, INT2NUM(p.width), INT2NUM(p.height), rgb);
}

// The image chunk of one image: decoded, resized and split into tokens by
// mtmd's preprocessing, which does not run the encoder.
struct image_chunk {
    mtmd_bitmap *bitmap;
    mtmd_input_chunks *chunks;
    const mtmd_input_chunk *image;
};

static void free_chunk(struct image_chunk *c) {
    if (c->chunks) mtmd_input_chunks_free(c->chunks);
    mtmd_bitmap_free(c->bitmap);
}

static void tokenize_image(mtmd_context *ctx, VALUE bytes, struct image_chunk *c) {
    struct picture p = read_picture(bytes);
    c->bitmap = mtmd_bitmap_init(p.width, p.height, p.pixels);
    p.release(p.pixels);
    c->chunks = NULL;
    c->image = NULL;
    const mtmd_bitmap *bitmaps[] = {c->bitmap};
    mtmd_input_text text = {mtmd_default_marker(), strlen(mtmd_default_marker()), false, true};
    c->chunks = mtmd_input_chunks_init();
    int32_t status = mtmd_tokenize(ctx, c->chunks, &text, bitmaps, 1);
    for (size_t i = 0; status == 0 && i < mtmd_input_chunks_size(c->chunks); ++i) {
        const mtmd_input_chunk *chunk = mtmd_input_chunks_get(c->chunks, i);
        if (mtmd_input_chunk_get_type(chunk) == MTMD_INPUT_CHUNK_TYPE_IMAGE) c->image = chunk;
    }
    if (!c->image) {
        free_chunk(c);
        rb_raise(rb_eArgError, "could not tokenize the image");
    }
}

// [positions, n_pos]: uint32 (t, y, x) per token relative to the image's first
// position, and the positions the image advances.
static VALUE chunk_positions(const mtmd_input_chunk *image) {
    size_t n = mtmd_input_chunk_get_n_tokens(image);
    const mtmd_image_tokens *tokens = mtmd_input_chunk_get_tokens_image(image);
    VALUE positions = rb_str_new(NULL, (long)(n * 3 * sizeof(uint32_t)));
    uint32_t *pos = (uint32_t *)RSTRING_PTR(positions);
    for (size_t i = 0; i < n; ++i) {
        struct mtmd_decoder_pos p = mtmd_image_tokens_get_decoder_pos(tokens, 0, i);
        pos[i * 3] = p.t;
        pos[i * 3 + 1] = p.y;
        pos[i * 3 + 2] = p.x;
    }
    return rb_ary_new_from_args(2, positions, INT2NUM(mtmd_input_chunk_get_n_pos(image)));
}

// Returns [positions, n_pos] (see chunk_positions) without encoding.
static VALUE vision_tokenize(VALUE self, VALUE value, VALUE bytes) {
    struct image_chunk c;
    tokenize_image(vision(value)->ctx, bytes, &c);
    VALUE result = chunk_positions(c.image);
    free_chunk(&c);
    return result;
}

/* Encoding takes seconds on the CPU and touches no Ruby object, so it releases
 * the GVL: the server's keepalives go on, which also find out whether the
 * client is still there. Only this may run the context meanwhile; tokenizing
 * with it is thread-safe. */
struct encoding {
    mtmd_context *ctx;
    const mtmd_input_chunk *image;
    int32_t status;
};

static void *encode_body(void *data) {
    struct encoding *e = data;
    e->status = mtmd_encode_chunk(e->ctx, e->image);
    return NULL;
}

// Returns [embeddings, positions, n_pos]: float32 rows of the model's input
// width, one per image token, then as tokenize.
static VALUE vision_encode(VALUE self, VALUE value, VALUE bytes) {
    struct vision *v = vision(value);
    struct image_chunk c;
    tokenize_image(v->ctx, bytes, &c);
    struct encoding e = {v->ctx, c.image, 0};
    rb_thread_call_without_gvl(encode_body, &e, NULL, NULL);
    if (e.status != 0) {
        free_chunk(&c);
        rb_raise(rb_eRuntimeError, "could not encode the image");
    }
    size_t n = mtmd_input_chunk_get_n_tokens(c.image);
    VALUE embeddings = rb_str_new((const char *)mtmd_get_output_embd(v->ctx), (long)(n * v->width * sizeof(float)));
    VALUE rest = chunk_positions(c.image);
    free_chunk(&c);
    return rb_ary_new_from_args(3, embeddings, rb_ary_entry(rest, 0), rb_ary_entry(rest, 1));
}

void citri_init_vision(VALUE citri) {
    mtmd_log_set(citri_log_problems, NULL);
    vision_class = rb_define_class_under(citri, "Vision", rb_cObject);
    rb_undef_alloc_func(vision_class);
    rb_define_singleton_method(vision_class, "native_open", vision_open, 6);
    rb_define_singleton_method(vision_class, "decode", vision_decode, 1);
    rb_define_singleton_method(vision_class, "close", vision_close, 1);
    rb_define_singleton_method(vision_class, "encode", vision_encode, 2);
    rb_define_singleton_method(vision_class, "tokenize", vision_tokenize, 2);
}
