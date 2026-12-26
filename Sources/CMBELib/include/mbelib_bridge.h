#ifndef MBELIB_BRIDGE_H
#define MBELIB_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct mbe_bridge_context mbe_bridge_context;

mbe_bridge_context *mbe_bridge_create(void);
void mbe_bridge_reset(mbe_bridge_context *ctx);
void mbe_bridge_destroy(mbe_bridge_context *ctx);

/// Decodes a single TIA-102.BABA P25 Phase 1 IMBE 7200x4400 frame (72 dibits = 144 bits)
/// into 160 normalized float samples at 8 kHz (in [-1.0, +1.0]).
/// Returns total FEC bit errors (errs2); sets *out_c0_errs and *out_muted (1 if silence/erasure muted).
int mbe_bridge_decode_p25_imbe(mbe_bridge_context *ctx,
                               const uint8_t *dibits72,
                               float *out160,
                               int *out_c0_errs,
                               int *out_muted,
                               uint8_t *out_bits88);

/// De-interleaves, PN-descrambles, and FEC-decodes 72 P25 IMBE dibits -> 88 payload bits
/// without synthesizing audio (useful for unit tests and inspection).
int mbe_bridge_deinterleave_ecc_imbe(const uint8_t *dibits72,
                                     uint8_t *out_bits88,
                                     int *out_c0_errs);

/// Encodes 88 IMBE payload bits -> 72 TIA-102.BABA P25 IMBE dibits (Golay(23,12), Hamming(15,11),
/// PN whitening, and TIA-102.BABA iW/iX/iY/iZ bit interleaving).
void mbe_bridge_encode_p25_imbe(const uint8_t *bits88, uint8_t *out_dibits72);

/// Builds a valid TIA-102.BABA voiced IMBE 7200x4400 frame (72 dibits) for demo RF / unit tests.
void mbe_bridge_build_test_imbe(double fundamental_hz, int gain_index, uint8_t *out_dibits72);

#ifdef __cplusplus
}
#endif

#endif /* MBELIB_BRIDGE_H */
