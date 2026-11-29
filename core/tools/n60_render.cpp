// E21 S11: n60_render, the offline host of libn60core. Renders a layout graph (n60/graph.h, n60_layout_graph_build)
// through n60_host_process on plain planar buffers, with no audio device and no platform framework, so the same
// engine runs on Linux, Windows and macOS under ctest. Not a realtime program: it allocates freely before and between
// blocks, never inside n60_host_process.
//
//   n60_render [--layout stereo|5.1|7.1] [--rate HZ] [--block N] [--max-block N] [--seconds S]
//              [--input FILE.wav | --sine HZ | --noise] [--input-gain-db G] [--output-gain-db G] [--protection]
//              [--output FILE.wav] [--hash] [--check [N]]
//
// --hash prints an FNV-1a hash of the rendered float bits. --check renders twice, with --block frames per call and
// with N frames (default 37, a different chunking), and fails unless the two outputs are bit-identical, finite and
// not silent: the engine's output must not depend on how a backend slices its buffers.
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#include "n60/graph.h"
#include "n60/host.h"

namespace {

struct Options {
    std::string layout = "stereo";
    double rate = 48000.0;
    uint32_t block = 480;
    uint32_t maxBlock = 256;
    double seconds = 0.25;
    std::string input;
    double sineHz = 0.0;
    bool noise = false;
    double inputGainDb = 0.0;
    double outputGainDb = 0.0;
    bool protection = false;
    std::string output;
    bool hash = false;
    bool check = false;
    uint32_t checkBlock = 37;
};

struct Audio {
    uint32_t channels = 0;
    double rate = 0.0;
    std::vector<std::vector<float>> lane;  // lane[c][frame]
};

bool readFile(const std::string &path, std::vector<uint8_t> &bytes) {
    FILE *f = std::fopen(path.c_str(), "rb");
    if (f == nullptr) return false;
    uint8_t buf[65536];
    size_t n;
    while ((n = std::fread(buf, 1, sizeof buf, f)) > 0) bytes.insert(bytes.end(), buf, buf + n);
    std::fclose(f);
    return true;
}

uint32_t le32(const uint8_t *p) { return p[0] | (p[1] << 8) | (p[2] << 16) | (static_cast<uint32_t>(p[3]) << 24); }
uint16_t le16(const uint8_t *p) { return static_cast<uint16_t>(p[0] | (p[1] << 8)); }

// RIFF/WAVE, PCM 16/24/32-bit integer or IEEE float 32-bit.
bool readWav(const std::string &path, Audio &out) {
    std::vector<uint8_t> b;
    if (!readFile(path, b) || b.size() < 44 || std::memcmp(b.data(), "RIFF", 4) != 0 ||
        std::memcmp(b.data() + 8, "WAVE", 4) != 0) {
        return false;
    }
    uint16_t format = 0, channels = 0, bits = 0;
    uint32_t rate = 0;
    size_t dataOff = 0, dataLen = 0;
    for (size_t pos = 12; pos + 8 <= b.size();) {
        const uint32_t len = le32(&b[pos + 4]);
        const size_t body = pos + 8;
        if (std::memcmp(&b[pos], "fmt ", 4) == 0 && body + 16 <= b.size()) {
            format = le16(&b[body]);
            channels = le16(&b[body + 2]);
            rate = le32(&b[body + 4]);
            bits = le16(&b[body + 14]);
        } else if (std::memcmp(&b[pos], "data", 4) == 0) {
            dataOff = body;
            dataLen = body + len <= b.size() ? len : b.size() - body;
            break;
        }
        pos = body + len + (len & 1u);
    }
    if (channels == 0 || dataOff == 0 || !((format == 1 && (bits == 16 || bits == 24 || bits == 32)) || (format == 3 && bits == 32))) {
        return false;
    }
    const size_t bytesPer = bits / 8u;
    const size_t frames = dataLen / (bytesPer * channels);
    out.channels = channels;
    out.rate = rate;
    out.lane.assign(channels, std::vector<float>(frames));
    for (size_t i = 0; i < frames; ++i) {
        for (uint32_t c = 0; c < channels; ++c) {
            const uint8_t *p = &b[dataOff + (i * channels + c) * bytesPer];
            float v;
            if (format == 3) {
                uint32_t u = le32(p);
                std::memcpy(&v, &u, 4);
            } else if (bits == 16) {
                v = static_cast<int16_t>(le16(p)) / 32768.0f;
            } else if (bits == 24) {
                int32_t s = static_cast<int32_t>((p[0] << 8) | (p[1] << 16) | (static_cast<uint32_t>(p[2]) << 24)) >> 8;
                v = static_cast<float>(s) / 8388608.0f;
            } else {
                v = static_cast<float>(static_cast<double>(static_cast<int32_t>(le32(p))) / 2147483648.0);
            }
            out.lane[c][i] = v;
        }
    }
    return true;
}

void put32(std::vector<uint8_t> &v, uint32_t x) {
    for (int i = 0; i < 4; ++i) v.push_back(static_cast<uint8_t>(x >> (8 * i)));
}
void put16(std::vector<uint8_t> &v, uint16_t x) {
    v.push_back(static_cast<uint8_t>(x));
    v.push_back(static_cast<uint8_t>(x >> 8));
}

bool writeWav(const std::string &path, const Audio &a) {
    const size_t frames = a.lane.empty() ? 0 : a.lane[0].size();
    std::vector<uint8_t> v;
    const uint32_t dataLen = static_cast<uint32_t>(frames * a.channels * 4u);
    v.insert(v.end(), {'R', 'I', 'F', 'F'});
    put32(v, 36u + dataLen);
    v.insert(v.end(), {'W', 'A', 'V', 'E', 'f', 'm', 't', ' '});
    put32(v, 16);
    put16(v, 3);
    put16(v, static_cast<uint16_t>(a.channels));
    put32(v, static_cast<uint32_t>(a.rate));
    put32(v, static_cast<uint32_t>(a.rate) * a.channels * 4u);
    put16(v, static_cast<uint16_t>(a.channels * 4u));
    put16(v, 32);
    v.insert(v.end(), {'d', 'a', 't', 'a'});
    put32(v, dataLen);
    for (size_t i = 0; i < frames; ++i) {
        for (uint32_t c = 0; c < a.channels; ++c) {
            uint32_t u;
            std::memcpy(&u, &a.lane[c][i], 4);
            put32(v, u);
        }
    }
    FILE *f = std::fopen(path.c_str(), "wb");
    if (f == nullptr) return false;
    const bool ok = std::fwrite(v.data(), 1, v.size(), f) == v.size();
    std::fclose(f);
    return ok;
}

// Deterministic test signal: a seeded LCG for noise, a sine otherwise; channel c is offset in phase or seed.
void synthesise(const Options &o, uint32_t channels, Audio &in) {
    const size_t frames = static_cast<size_t>(o.seconds * o.rate);
    in.channels = channels;
    in.rate = o.rate;
    in.lane.assign(channels, std::vector<float>(frames));
    for (uint32_t c = 0; c < channels; ++c) {
        uint32_t state = 0x1234567u + 7919u * c;
        for (size_t i = 0; i < frames; ++i) {
            if (o.noise) {
                state = state * 1664525u + 1013904223u;
                in.lane[c][i] = 0.25f * (static_cast<float>(state >> 8) / 8388608.0f - 1.0f);
            } else {
                const double hz = o.sineHz > 0.0 ? o.sineHz : 997.0;
                in.lane[c][i] = static_cast<float>(0.25 * std::sin(2.0 * 3.14159265358979323846 * hz * (c + 1) *
                                                                   static_cast<double>(i) / o.rate));
            }
        }
    }
}

n60_graph *buildGraph(const Options &o, uint32_t &channels) {
    n60_layout layout;
    const uint32_t id = o.layout == "stereo" ? N60_LAYOUT_STEREO : o.layout == "5.1" ? N60_LAYOUT_5_1 :
                        o.layout == "7.1" ? N60_LAYOUT_7_1 : N60_LAYOUT_CUSTOM;
    if (n60_layout_standard(id, &layout) != N60_STATUS_OK) return nullptr;
    channels = layout.channelCount;
    n60_layout_options opt;
    std::memset(&opt, 0, sizeof opt);
    opt.structSize = sizeof opt;
    opt.sampleRate = o.rate;
    opt.maxBlockFrames = o.maxBlock;
    opt.layout = &layout;
    opt.mode = N60_MODE_SPEAKERS;
    opt.inputGain = static_cast<float>(std::pow(10.0, o.inputGainDb / 20.0));
    opt.outputGain = static_cast<float>(std::pow(10.0, o.outputGainDb / 20.0));
    opt.protection = o.protection ? 1u : 0u;
    n60_layout_graph *lg = nullptr;
    if (n60_layout_graph_build(&opt, &lg) != N60_STATUS_OK) return nullptr;
    n60_graph *graph = nullptr;
    const n60_status st = n60_graph_build(n60_layout_graph_desc(lg), &graph);
    n60_layout_graph_free(lg);
    return st == N60_STATUS_OK ? graph : nullptr;
}

// Renders `in` in calls of `block` frames through n60_host_process; returns false on a host or graph fault.
bool render(const Options &o, const Audio &in, uint32_t block, Audio &out, n60_host_stats &stats) {
    uint32_t channels = 0;
    n60_graph *graph = buildGraph(o, channels);
    if (graph == nullptr) return false;
    n60_host host;
    if (n60_host_init(&host, o.rate, o.maxBlock) != N60_STATUS_OK) return false;
    const size_t frames = in.lane[0].size();
    out.channels = channels;
    out.rate = o.rate;
    out.lane.assign(channels, std::vector<float>(frames));
    std::vector<std::vector<float>> scratchIn(channels, std::vector<float>(block)), scratchOut(channels, std::vector<float>(block));
    bool ok = true;
    for (size_t pos = 0; pos < frames && ok; pos += block) {
        const uint32_t n = static_cast<uint32_t>(frames - pos < block ? frames - pos : block);
        const float *inLane[N60_HOST_MAX_LANES];
        float *outLane[N60_HOST_MAX_LANES];
        for (uint32_t c = 0; c < channels; ++c) {
            std::memcpy(scratchIn[c].data(), in.lane[c].data() + pos, n * sizeof(float));
            inLane[c] = scratchIn[c].data();
            outLane[c] = scratchOut[c].data();
        }
        n60_host_block hb;
        std::memset(&hb, 0, sizeof hb);
        hb.structSize = sizeof hb;
        hb.frames = n;
        hb.lanes = channels;
        hb.in = inLane;
        hb.out = outLane;
        hb.timing.sampleTime = static_cast<double>(pos);
        hb.timing.flags = N60_HOST_TIME_SAMPLE_VALID;
        hb.outputLanes = channels;
        ok = n60_host_process(&host, graph, &hb) == N60_STATUS_OK;
        for (uint32_t c = 0; c < channels; ++c) std::memcpy(out.lane[c].data() + pos, scratchOut[c].data(), n * sizeof(float));
    }
    n60_host_read_stats(&host, &stats);
    n60_graph_retire(graph);
    return ok && stats.graphFaults == 0;
}

uint64_t hashAudio(const Audio &a) {
    uint64_t h = 1469598103934665603ull;
    const size_t frames = a.lane.empty() ? 0 : a.lane[0].size();
    for (size_t i = 0; i < frames; ++i) {
        for (uint32_t c = 0; c < a.channels; ++c) {
            uint32_t u;
            std::memcpy(&u, &a.lane[c][i], 4);
            for (int s = 0; s < 4; ++s) {
                h ^= (u >> (8 * s)) & 0xffu;
                h *= 1099511628211ull;
            }
        }
    }
    return h;
}

bool parse(int argc, char **argv, Options &o) {
    for (int i = 1; i < argc; ++i) {
        const std::string a = argv[i];
        auto next = [&](const char *&v) { if (i + 1 >= argc) return false; v = argv[++i]; return true; };
        const char *v = nullptr;
        if (a == "--layout" && next(v)) o.layout = v;
        else if (a == "--rate" && next(v)) o.rate = std::atof(v);
        else if (a == "--block" && next(v)) o.block = static_cast<uint32_t>(std::atoi(v));
        else if (a == "--max-block" && next(v)) o.maxBlock = static_cast<uint32_t>(std::atoi(v));
        else if (a == "--seconds" && next(v)) o.seconds = std::atof(v);
        else if (a == "--input" && next(v)) o.input = v;
        else if (a == "--sine" && next(v)) o.sineHz = std::atof(v);
        else if (a == "--noise") o.noise = true;
        else if (a == "--input-gain-db" && next(v)) o.inputGainDb = std::atof(v);
        else if (a == "--output-gain-db" && next(v)) o.outputGainDb = std::atof(v);
        else if (a == "--protection") o.protection = true;
        else if (a == "--output" && next(v)) o.output = v;
        else if (a == "--hash") o.hash = true;
        else if (a == "--check") {
            o.check = true;
            if (i + 1 < argc && argv[i + 1][0] != '-') o.checkBlock = static_cast<uint32_t>(std::atoi(argv[++i]));
        } else {
            std::fprintf(stderr, "n60_render: bad argument %s\n", a.c_str());
            return false;
        }
    }
    return o.rate > 0.0 && o.block > 0 && o.maxBlock > 0 && o.checkBlock > 0;
}

}  // namespace

int main(int argc, char **argv) {
    Options o;
    if (!parse(argc, argv, o)) return 2;
    Audio in;
    uint32_t channels = 0;
    {
        n60_graph *probe = buildGraph(o, channels);
        if (probe == nullptr) {
            std::fprintf(stderr, "n60_render: cannot build the %s graph at %.0f Hz\n", o.layout.c_str(), o.rate);
            return 1;
        }
        n60_graph_retire(probe);
    }
    if (!o.input.empty()) {
        if (!readWav(o.input, in) || in.channels > channels) {
            std::fprintf(stderr, "n60_render: cannot read %s (PCM16/24/32 or float32, at most %u channels)\n", o.input.c_str(), channels);
            return 1;
        }
        o.rate = in.rate;
        while (in.lane.size() < channels) in.lane.emplace_back(in.lane[0].size(), 0.0f);
        in.channels = channels;
    } else {
        synthesise(o, channels, in);
    }
    Audio out;
    n60_host_stats stats;
    if (!render(o, in, o.block, out, stats)) {
        std::fprintf(stderr, "n60_render: render failed (graph faults %llu)\n", static_cast<unsigned long long>(stats.graphFaults));
        return 1;
    }
    const uint64_t h = hashAudio(out);
    if (o.check) {
        Audio other;
        n60_host_stats stats2;
        if (!render(o, in, o.checkBlock, other, stats2) || hashAudio(other) != h) {
            std::fprintf(stderr, "n60_render: output depends on the block size (%u vs %u frames)\n", o.block, o.checkBlock);
            return 1;
        }
        double energy = 0.0;
        for (const auto &lane : out.lane) {
            for (float x : lane) {
                if (!std::isfinite(x)) { std::fprintf(stderr, "n60_render: non-finite output\n"); return 1; }
                energy += static_cast<double>(x) * x;
            }
        }
        if (!(energy > 0.0)) { std::fprintf(stderr, "n60_render: silent output\n"); return 1; }
    }
    if (!o.output.empty() && !writeWav(o.output, out)) {
        std::fprintf(stderr, "n60_render: cannot write %s\n", o.output.c_str());
        return 1;
    }
    if (o.hash || o.check) std::printf("%s %.0f %016llx\n", o.layout.c_str(), o.rate, static_cast<unsigned long long>(h));
    return 0;
}
