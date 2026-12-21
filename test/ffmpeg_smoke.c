/*
 * Smoke test for the FFmpeg Windows build: checks the libraries that were built are usable.
 *  - prints the FFmpeg version,
 *  - looks up the decoders that are expected to be enabled (flac, wmapro, amrnb),
 *  - decodes an embedded 132-byte FLAC file (256 samples, mono, 8 kHz, sample[i] = i*100 - 12800)
 *    through avformat (memory AVIOContext) + avcodec, and checks the sample count and values.
 * Exit code 0 only if every check passes.
 */
#include <stdio.h>
#include <string.h>
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/avutil.h>

static const unsigned char flac_data[] = {
  0x66, 0x4c, 0x61, 0x43, 0x00, 0x00, 0x00, 0x22, 0x10, 0x00, 0x10, 0x00,
  0x00, 0x00, 0x2e, 0x00, 0x00, 0x2e, 0x01, 0xf4, 0x00, 0xf0, 0x00, 0x00,
  0x01, 0x00, 0x86, 0x4e, 0x1c, 0x94, 0x25, 0xc0, 0x89, 0xb0, 0x9a, 0xd7,
  0x9d, 0xa3, 0xcf, 0x6a, 0x6f, 0x2c, 0x84, 0x00, 0x00, 0x28, 0x20, 0x00,
  0x00, 0x00, 0x72, 0x65, 0x66, 0x65, 0x72, 0x65, 0x6e, 0x63, 0x65, 0x20,
  0x6c, 0x69, 0x62, 0x46, 0x4c, 0x41, 0x43, 0x20, 0x31, 0x2e, 0x35, 0x2e,
  0x30, 0x20, 0x32, 0x30, 0x32, 0x35, 0x30, 0x32, 0x31, 0x31, 0x00, 0x00,
  0x00, 0x00, 0xff, 0xf8, 0x84, 0x08, 0x00, 0x82, 0x15, 0x73, 0x80, 0xce,
  0x64, 0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
  0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
  0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xfc, 0xa7, 0xf3
};

#define NSAMPLES 256

static int failures;
#define CHECK(cond, ...) do { if (!(cond)) { printf("FAIL: " __VA_ARGS__); printf("\n"); failures++; } else { printf("ok:   " __VA_ARGS__); printf("\n"); } } while (0)

struct membuf { const unsigned char *data; size_t size, pos; };

static int mem_read(void *opaque, uint8_t *buf, int size)
{
    struct membuf *m = opaque;
    size_t left = m->size - m->pos;
    if (!left)
        return AVERROR_EOF;
    if ((size_t)size > left)
        size = (int)left;
    memcpy(buf, m->data + m->pos, size);
    m->pos += size;
    return size;
}

static void check_decoder(const char *name)
{
    CHECK(avcodec_find_decoder_by_name(name) != NULL, "decoder '%s' is available", name);
}

static int decode_flac(void)
{
    struct membuf m = { flac_data, sizeof(flac_data), 0 };
    unsigned char *iobuf = av_malloc(4096);
    AVIOContext *io = avio_alloc_context(iobuf, 4096, 0, &m, mem_read, NULL, NULL);
    AVFormatContext *fmt = avformat_alloc_context();
    AVCodecContext *dec = NULL;
    AVPacket *pkt = av_packet_alloc();
    AVFrame *frame = av_frame_alloc();
    int total = 0, bad = 0, ret;

    fmt->pb = io;
    ret = avformat_open_input(&fmt, "test.flac", NULL, NULL);
    CHECK(ret >= 0, "avformat_open_input on embedded FLAC (ret=%d)", ret);
    if (ret < 0)
        return 1;
    CHECK(avformat_find_stream_info(fmt, NULL) >= 0, "avformat_find_stream_info");
    CHECK(fmt->nb_streams == 1, "one stream (%u)", fmt->nb_streams);
    AVStream *st = fmt->streams[0];
    CHECK(st->codecpar->codec_id == AV_CODEC_ID_FLAC, "codec is FLAC");
    CHECK(st->codecpar->sample_rate == 8000, "sample rate 8000 (%d)", st->codecpar->sample_rate);
    CHECK(st->codecpar->ch_layout.nb_channels == 1, "mono (%d)", st->codecpar->ch_layout.nb_channels);

    const AVCodec *codec = avcodec_find_decoder(st->codecpar->codec_id);
    dec = avcodec_alloc_context3(codec);
    avcodec_parameters_to_context(dec, st->codecpar);
    CHECK(avcodec_open2(dec, codec, NULL) == 0, "avcodec_open2 (%s)", codec ? codec->name : "none");

    while (av_read_frame(fmt, pkt) >= 0) {
        avcodec_send_packet(dec, pkt);
        av_packet_unref(pkt);
        while (avcodec_receive_frame(dec, frame) == 0) {
            if (frame->format != AV_SAMPLE_FMT_S16 && frame->format != AV_SAMPLE_FMT_S16P) {
                printf("unexpected sample format %d\n", frame->format);
                bad++;
            } else {
                const short *s = (const short *)frame->data[0];
                for (int i = 0; i < frame->nb_samples; i++, total++)
                    if (s[i] != (short)((total) * 100 - 12800))
                        bad++;
            }
            av_frame_unref(frame);
        }
    }
    avcodec_send_packet(dec, NULL);
    while (avcodec_receive_frame(dec, frame) == 0) {
        total += frame->nb_samples;
        av_frame_unref(frame);
    }
    CHECK(total == NSAMPLES, "decoded %d samples (expected %d)", total, NSAMPLES);
    CHECK(bad == 0, "all decoded sample values match (%d mismatches)", bad);

    av_frame_free(&frame);
    av_packet_free(&pkt);
    avcodec_free_context(&dec);
    avformat_close_input(&fmt);
    av_freep(&io->buffer);
    avio_context_free(&io);
    return 0;
}

int main(void)
{
    printf("ffmpeg %s, avcodec %u, avformat %u, avutil %u\n", av_version_info(),
           avcodec_version(), avformat_version(), avutil_version());
    printf("license: %s\n", avutil_license());
    printf("configuration: %s\n", avcodec_configuration());
    CHECK(strcmp(avutil_license(), "GPL version 2 or later") == 0, "license is 'GPL version 2 or later'");
    check_decoder("flac");
    check_decoder("wmapro");
    check_decoder("amrnb");
    decode_flac();
    printf(failures ? "RESULT: %d check(s) FAILED\n" : "RESULT: all checks passed\n", failures);
    return failures ? 1 : 0;
}
