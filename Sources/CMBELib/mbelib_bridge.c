#include "mbelib_bridge.h"
#include "mbelib.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>

extern const int bo[48][79][2];
extern const float ba[48][5][2];

struct mbe_bridge_context {
    mbe_parms cur_mp;
    mbe_parms prev_mp;
    mbe_parms prev_mp_enhanced;
};

/*
 * TIA-102.BABA Section 7.5 P25 Phase 1 IMBE 144-bit interleave schedule
 * (identical to DSD p25p1_const.h iW/iX/iY/iZ).
 */
static const int p25_iW[72] = {
    0, 2, 4, 1, 3, 5,
    0, 2, 4, 1, 3, 6,
    0, 2, 4, 1, 3, 6,
    0, 2, 4, 1, 3, 6,
    0, 2, 4, 1, 3, 6,
    0, 2, 4, 1, 3, 6,
    0, 2, 5, 1, 3, 6,
    0, 2, 5, 1, 3, 6,
    0, 2, 5, 1, 3, 7,
    0, 2, 5, 1, 3, 7,
    0, 2, 5, 1, 4, 7,
    0, 3, 5, 2, 4, 7
};

static const int p25_iX[72] = {
    22, 20, 10, 20, 18, 0,
    20, 18,  8, 18, 16, 13,
    18, 16,  6, 16, 14, 11,
    16, 14,  4, 14, 12,  9,
    14, 12,  2, 12, 10,  7,
    12, 10,  0, 10,  8,  5,
    10,  8, 13,  8,  6,  3,
     8,  6, 11,  6,  4,  1,
     6,  4,  9,  4,  2,  6,
     4,  2,  7,  2,  0,  4,
     2,  0,  5,  0, 13,  2,
     0, 21,  3, 21, 11,  0
};

static const int p25_iY[72] = {
    1, 3, 5, 0, 2, 4,
    1, 3, 6, 0, 2, 4,
    1, 3, 6, 0, 2, 4,
    1, 3, 6, 0, 2, 4,
    1, 3, 6, 0, 2, 4,
    1, 3, 6, 0, 2, 5,
    1, 3, 6, 0, 2, 5,
    1, 3, 6, 0, 2, 5,
    1, 3, 6, 0, 2, 5,
    1, 3, 7, 0, 2, 5,
    1, 4, 7, 0, 3, 5,
    2, 4, 7, 1, 3, 5
};

static const int p25_iZ[72] = {
    21, 19,  1, 21, 19,  9,
    19, 17, 14, 19, 17,  7,
    17, 15, 12, 17, 15,  5,
    15, 13, 10, 15, 13,  3,
    13, 11,  8, 13, 11,  1,
    11,  9,  6, 11,  9, 14,
     9,  7,  4,  9,  7, 12,
     7,  5,  2,  7,  5, 10,
     5,  3,  0,  5,  3,  8,
     3,  1,  5,  3,  1,  6,
     1, 14,  3,  1, 22,  4,
    22, 12,  1, 22, 20,  2
};

/* Non-standard Motorola fill c0 word (DSD issue #24): treat as silence */
static const char non_standard_c0[23] = {
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 0, 0, 0, 0, 0
};

/* TIA-102.BABA Golay(23,12) generator rows (matches mbelib ecc_const.h) */
static const int enc_golay_gen[12] = {
    0x63a, 0x31d, 0x7b4, 0x3da, 0x1ed, 0x6cc, 0x366, 0x1b3, 0x6e3, 0x54b, 0x49f, 0x475
};

/* TIA-102.BABA Hamming(15,11) parity masks (matches mbelib ecc_const.h) */
static const int enc_hamming_gen[4] = {
    0x7f08, 0x78e4, 0x66d2, 0x55b1
};

mbe_bridge_context *mbe_bridge_create(void) {
    mbe_bridge_context *ctx = (mbe_bridge_context *)calloc(1, sizeof(mbe_bridge_context));
    if (ctx) {
        mbe_initMbeParms(&ctx->cur_mp, &ctx->prev_mp, &ctx->prev_mp_enhanced);
    }
    return ctx;
}

void mbe_bridge_reset(mbe_bridge_context *ctx) {
    if (!ctx) return;
    mbe_initMbeParms(&ctx->cur_mp, &ctx->prev_mp, &ctx->prev_mp_enhanced);
}

void mbe_bridge_destroy(mbe_bridge_context *ctx) {
    free(ctx);
}

static void deinterleave_dibits(const uint8_t *dibits72, char imbe_fr[8][23]) {
    memset(imbe_fr, 0, 8 * 23);
    for (int j = 0; j < 72; j++) {
        uint8_t d = dibits72[j] & 0x03;
        imbe_fr[p25_iW[j]][p25_iX[j]] = (char)((d >> 1) & 1);
        imbe_fr[p25_iY[j]][p25_iZ[j]] = (char)(d & 1);
    }
}

int mbe_bridge_deinterleave_ecc_imbe(const uint8_t *dibits72,
                                     uint8_t *out_bits88,
                                     int *out_c0_errs) {
    char imbe_fr[8][23];
    char imbe_d[88];
    deinterleave_dibits(dibits72, imbe_fr);

    int errs0 = mbe_eccImbe7200x4400C0(imbe_fr);
    mbe_demodulateImbe7200x4400Data(imbe_fr);
    int errs2 = errs0 + mbe_eccImbe7200x4400Data(imbe_fr, imbe_d);

    if (out_c0_errs) *out_c0_errs = errs0;
    if (out_bits88) {
        for (int i = 0; i < 88; i++) {
            out_bits88[i] = (uint8_t)(imbe_d[i] & 1);
        }
    }
    return errs2;
}

int mbe_bridge_decode_p25_imbe(mbe_bridge_context *ctx,
                               const uint8_t *dibits72,
                               float *out160,
                               int *out_c0_errs,
                               int *out_muted,
                               uint8_t *out_bits88) {
    if (!ctx || !dibits72 || !out160) return 0;

    char imbe_fr[8][23];
    char imbe_d[88];
    char err_str[64];
    memset(err_str, 0, sizeof(err_str));
    memset(imbe_d, 0, sizeof(imbe_d));

    deinterleave_dibits(dibits72, imbe_fr);

    /* Check for Motorola non-standard fill c0 word */
    if (memcmp(imbe_fr[0], non_standard_c0, 23) == 0) {
        memset(out160, 0, 160 * sizeof(float));
        if (out_c0_errs) *out_c0_errs = 0;
        if (out_muted) *out_muted = 1;
        if (out_bits88) memset(out_bits88, 0, 88);
        return 0;
    }

    int errs = 0;
    int errs2 = 0;
    float raw160[160];

    /* uvquality = 3 matches DSD default for natural unvoiced speech */
    mbe_processImbe7200x4400Framef(raw160, &errs, &errs2, err_str,
                                   imbe_fr, imbe_d,
                                   &ctx->cur_mp, &ctx->prev_mp, &ctx->prev_mp_enhanced,
                                   3);

    /* mbelib mbe_floattoshort uses gain=7 into ±32760 -> normalized scale = 7.0 / 32768.0 */
    const float scale = 7.0f / 32768.0f;
    for (int i = 0; i < 160; i++) {
        float v = raw160[i] * scale;
        if (v > 0.98f) v = 0.98f;
        else if (v < -0.98f) v = -0.98f;
        out160[i] = v;
    }

    if (out_c0_errs) *out_c0_errs = errs;
    if (out_muted) *out_muted = (strchr(err_str, 'M') != NULL) ? 1 : 0;
    if (out_bits88) {
        for (int i = 0; i < 88; i++) {
            out_bits88[i] = (uint8_t)(imbe_d[i] & 1);
        }
    }
    return errs2;
}

static uint32_t encode_golay23_12_u(uint16_t data12) {
    uint32_t d = (uint32_t)(data12 & 0x0FFF);
    uint32_t parity = 0;
    for (int i = 0; i < 12; i++) {
        if ((d >> (11 - i)) & 1) {
            parity ^= (uint32_t)enc_golay_gen[i];
        }
    }
    return (d << 11) | (parity & 0x7FF);
}

static uint16_t encode_hamming15_11_u(uint16_t data11) {
    uint16_t block = (uint16_t)((data11 & 0x07FF) << 4);
    uint16_t parity = 0;
    for (int i = 0; i < 4; i++) {
        int masked = block & (enc_hamming_gen[i] & 0x7FF0);
        int p = 0;
        for (int b = 4; b < 15; b++) {
            p ^= (masked >> b) & 1;
        }
        parity = (uint16_t)((parity << 1) | (p & 1));
    }
    return (uint16_t)(block | (parity & 0x0F));
}

void mbe_bridge_encode_p25_imbe(const uint8_t *bits88, uint8_t *out_dibits72) {
    char imbe_fr[8][23];
    memset(imbe_fr, 0, sizeof(imbe_fr));

    int pos = 0;
    /* u_0..u_3: 12-bit Golay(23,12) words */
    for (int w = 0; w < 4; w++) {
        uint16_t d12 = 0;
        for (int b = 0; b < 12; b++) {
            d12 = (uint16_t)((d12 << 1) | (bits88[pos++] & 1));
        }
        uint32_t cw = encode_golay23_12_u(d12);
        for (int j = 22; j >= 0; j--) {
            imbe_fr[w][j] = (char)((cw >> j) & 1);
        }
    }

    /* u_4..u_6: 11-bit Hamming(15,11) words */
    for (int w = 4; w < 7; w++) {
        uint16_t d11 = 0;
        for (int b = 0; b < 11; b++) {
            d11 = (uint16_t)((d11 << 1) | (bits88[pos++] & 1));
        }
        uint16_t cw = encode_hamming15_11_u(d11);
        for (int j = 14; j >= 0; j--) {
            imbe_fr[w][j] = (char)((cw >> j) & 1);
        }
    }

    /* u_7: 7 unprotected bits */
    for (int j = 6; j >= 0; j--) {
        imbe_fr[7][j] = (char)(bits88[pos++] & 1);
    }

    /* Apply TIA-102.BABA PN whitening (involutory XOR!) */
    mbe_demodulateImbe7200x4400Data(imbe_fr);

    /* Interleave back into 72 dibits via iW/iX/iY/iZ */
    for (int j = 0; j < 72; j++) {
        uint8_t b1 = (uint8_t)(imbe_fr[p25_iW[j]][p25_iX[j]] & 1);
        uint8_t b0 = (uint8_t)(imbe_fr[p25_iY[j]][p25_iZ[j]] & 1);
        out_dibits72[j] = (uint8_t)((b1 << 1) | b0);
    }
}

void mbe_bridge_build_test_imbe(double fundamental_hz, int gain_index, uint8_t *out_dibits72) {
    uint8_t bits88[88];
    memset(bits88, 0, sizeof(bits88));

    double period = 8000.0 / (fundamental_hz < 65.0 ? 65.0 : fundamental_hz);
    if (period < 20.0) period = 20.0;
    if (period > 122.0) period = 122.0;

    int b0 = (int)llround(period * 2.0 - 39.5);
    if (b0 < 0) b0 = 0;
    if (b0 > 207) b0 = 207;

    /* TIA-102.BABA b0 split: top 6 bits in imbe_d[0..5], bottom 2 bits in imbe_d[85..86] */
    bits88[0] = (uint8_t)((b0 >> 7) & 1);
    bits88[1] = (uint8_t)((b0 >> 6) & 1);
    bits88[2] = (uint8_t)((b0 >> 5) & 1);
    bits88[3] = (uint8_t)((b0 >> 4) & 1);
    bits88[4] = (uint8_t)((b0 >> 3) & 1);
    bits88[5] = (uint8_t)((b0 >> 2) & 1);
    bits88[85] = (uint8_t)((b0 >> 1) & 1);
    bits88[86] = (uint8_t)(b0 & 1);

    float w0 = (float)(4.0 * M_PI / ((double)b0 + 39.5));
    int L = (int)(0.9254 * (int)((M_PI / w0) + 0.25));
    if (L < 9) L = 9;
    if (L > 56) L = 56;
    int L9 = L - 9;

    int K = (L < 37) ? (L + 2) / 3 : 12;
    if (gain_index < 0) gain_index = 0;
    if (gain_index > 63) gain_index = 63;

    /* Populate bb[b][bit] for b1 (voiced bands), b2 (gain), b3..b7 (neutral mid-scale DCT) */
    uint8_t bb[58][12];
    memset(bb, 0, sizeof(bb));

    /* All lower voicing bands = voiced (1) */
    for (int k = 0; k < K; k++) {
        bb[1][k] = 1;
    }

    /* b2: 6-bit gain index */
    for (int j = 0; j < 6; j++) {
        bb[2][j] = (uint8_t)((gain_index >> j) & 1);
    }

    /* b3..b7: neutral mid-scale (2^(bits-1)) so Ri stays flat */
    for (int m = 0; m < 5; m++) {
        int nbits = (int)ba[L9][m][0];
        int mid = (nbits > 0) ? (1 << (nbits - 1)) : 0;
        for (int j = 0; j < nbits && j < 12; j++) {
            bb[m + 3][j] = (uint8_t)((mid >> j) & 1);
        }
    }

    /* Write bb back into imbe_d[6..84] via TIA-102.BABA bo[L9] bit-order table */
    for (int i = 0; i < 79; i++) {
        int bIdx = bo[L9][i][0];
        int bitIdx = bo[L9][i][1];
        if (bIdx >= 0 && bIdx < 58 && bitIdx >= 0 && bitIdx < 12) {
            bits88[6 + i] = bb[bIdx][bitIdx];
        }
    }

    mbe_bridge_encode_p25_imbe(bits88, out_dibits72);
}
