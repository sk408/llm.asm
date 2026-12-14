// check_batch.cpp - rebuilds test_hello's --dump-batch output with Intel's
// generated Xe2 command structs (intel/compute-runtime,
// shared/source/generated/xe2_hpg_core/hw_cmds_generated_xe2_hpg_core.inl)
// and compares it byte for byte. Build-time check only (make verify-cmds).
//
//   ./test_hello --dump-batch | ./check_batch
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <vector>

#define BITFIELD_RANGE(a, b) ((b) - (a) + 1)
#define UNRECOVERABLE_IF(x) assert(!(x))
#define STATIC_ASSERT(...) static_assert(__VA_ARGS__, "")
namespace NEO {
template <class T> constexpr T maxNBitValue(int n) { return (T(1) << n) - 1; }
namespace TypeTraits { template <class T> constexpr bool isPodV = true; }
} // namespace NEO
#include XE2_CMDS_INL   // patched copy: see Makefile verify-cmds

// Must match test_hello.asm's DUMP_* constants and M1 launch.
static const uint64_t kKernelVa = 0x0000123456789040ull;
static const uint64_t kOutVa = 0x00007F0000010000ull;
static const uint32_t kThreads = 1280, kGroups = 256 / 16;

template <class T> static void put(std::vector<uint8_t> &v, const T &c) {
    const uint8_t *p = reinterpret_cast<const uint8_t *>(&c);
    v.insert(v.end(), p, p + sizeof(T));
}

int main() {
    std::vector<uint8_t> want;

    auto pc0 = PIPE_CONTROL::sInit();
    pc0.setCommandStreamerStallEnable(1);
    pc0.setStateCacheInvalidationEnable(1);
    pc0.setConstantCacheInvalidationEnable(1);
    pc0.setTextureCacheInvalidationEnable(1);
    pc0.setInstructionCacheInvalidateEnable(1);
    put(want, pc0);

    auto sba = STATE_BASE_ADDRESS::sInit();
    sba.setGeneralStateBaseAddressModifyEnable(1);
    sba.setSurfaceStateBaseAddressModifyEnable(1);
    sba.setDynamicStateBaseAddressModifyEnable(1);
    sba.setInstructionBaseAddressModifyEnable(1);
    sba.setInstructionBaseAddress(kKernelVa & ~0xFFFull);
    sba.setGeneralStateBufferSizeModifyEnable(1);
    sba.setGeneralStateBufferSize(0xFFFFF);
    sba.setDynamicStateBufferSizeModifyEnable(1);
    sba.setDynamicStateBufferSize(0xFFFFF);
    sba.setInstructionBufferSizeModifyEnable(1);
    sba.setInstructionBufferSize(0xFFFFF);
    sba.setBindlessSurfaceStateBaseAddressModifyEnable(1);
    sba.setBindlessSamplerStateBaseAddressModifyEnable(1);
    put(want, sba);

    auto cfe = CFE_STATE::sInit();
    cfe.setMaximumNumberOfThreads(kThreads);
    put(want, cfe);

    auto cw = COMPUTE_WALKER::sInit();
    cw.setSimdSize(COMPUTE_WALKER::SIMD_SIZE_SIMT16);
    cw.setMessageSimd(COMPUTE_WALKER::MESSAGE_SIMD_SIMT16);
    cw.setEmitInlineParameter(1);
    cw.setExecutionMask(0xFFFF);
    cw.setThreadGroupIdXDimension(kGroups);
    cw.setThreadGroupIdYDimension(1);
    cw.setThreadGroupIdZDimension(1);
    auto &idd = cw.getInterfaceDescriptor();
    idd.setKernelStartPointer(kKernelVa & 0xFC0);
    idd.setNumberOfThreadsInGpgpuThreadGroup(1);
    uint32_t inl[8] = {uint32_t(kOutVa), uint32_t(kOutVa >> 32)};
    memcpy(cw.getInlineDataPointer(), inl, sizeof(inl));
    put(want, cw);

    auto pc1 = PIPE_CONTROL::sInit();
    pc1.setCommandStreamerStallEnable(1);
    pc1.setDataportFlush(1);
    pc1.setUnTypedDataPortCacheFlush(1);
    pc1.setDcFlushEnable(1);
    put(want, pc1);

    put(want, MI_BATCH_BUFFER_END::sInit());
    put(want, uint32_t(0)); // MI_NOOP pad

    std::vector<uint8_t> got;
    int c;
    while ((c = getchar()) != EOF) got.push_back(uint8_t(c));

    if (got.size() != want.size()) {
        printf("[FAIL] batch is %zu bytes, Intel headers give %zu\n", got.size(), want.size());
        return 1;
    }
    int bad = 0;
    for (size_t i = 0; i < want.size(); i += 4) {
        uint32_t g, w;
        memcpy(&g, &got[i], 4);
        memcpy(&w, &want[i], 4);
        if (g != w) {
            printf("[FAIL] dword %zu: got %08x want %08x\n", i / 4, g, w);
            bad++;
        }
    }
    if (bad) return 1;
    printf("[PASS] batch: %zu bytes match Intel's Xe2 command headers\n", want.size());
    return 0;
}
