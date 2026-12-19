#ifndef SWIFTZIP_CZLIB_SHIM_H
#define SWIFTZIP_CZLIB_SHIM_H

#include <zlib.h>

/*
 * One pass of inflate or deflate with the buffers passed as arguments.
 *
 * zlib takes its buffers through fields of the z_stream, and a stream that lives across calls
 * would keep those addresses after the caller's buffers are gone. These wrappers set the
 * fields, call zlib and clear them again, so no address outlives the call. `consumed` and
 * `produced` report how far zlib got.
 */
typedef struct {
    int status;
    uInt consumed;
    uInt produced;
} swiftzip_pass;

static inline swiftzip_pass swiftzip_inflate(z_stream *stream,
                                             const Bytef *input, uInt input_length,
                                             Bytef *output, uInt output_length,
                                             int flush) {
    swiftzip_pass pass;
    stream->next_in = (Bytef *)input;
    stream->avail_in = input_length;
    stream->next_out = output;
    stream->avail_out = output_length;
    pass.status = inflate(stream, flush);
    pass.consumed = input_length - stream->avail_in;
    pass.produced = output_length - stream->avail_out;
    stream->next_in = 0;
    stream->next_out = 0;
    return pass;
}

static inline swiftzip_pass swiftzip_deflate(z_stream *stream,
                                             const Bytef *input, uInt input_length,
                                             Bytef *output, uInt output_length,
                                             int flush) {
    swiftzip_pass pass;
    stream->next_in = (Bytef *)input;
    stream->avail_in = input_length;
    stream->next_out = output;
    stream->avail_out = output_length;
    pass.status = deflate(stream, flush);
    pass.consumed = input_length - stream->avail_in;
    pass.produced = output_length - stream->avail_out;
    stream->next_in = 0;
    stream->next_out = 0;
    return pass;
}

#endif
