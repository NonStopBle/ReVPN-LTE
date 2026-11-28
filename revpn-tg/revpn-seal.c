/*
 * revpn-seal — passphrase encryption for ReVPN peer tokens sent via Telegram.
 *
 *   revpn-seal enc KEYFILE LABEL  < plaintext  > sealed
 *   revpn-seal dec KEYFILE LABEL  < sealed     > plaintext   (exit 1 on failure)
 *
 * KEYFILE holds the shared passphrase (first line; read from a file so it never
 * appears in argv or the environment). LABEL is bound into the ciphertext as
 * associated data — we pass the peer ID, so a sealed token cannot be cut from
 * one peer's line and pasted onto another's without failing authentication.
 *
 * Crypto (Monocypher 4, vendored):
 *   key   = Argon2i(passphrase, salt16, 8 MiB, 3 passes) -> 32 bytes
 *   box   = XChaCha20-Poly1305(key, nonce24, ad="revpn-tg/1|"LABEL)
 *   wire  = "s1." base64url(salt16 | nonce24 | mac16 | ciphertext)
 * A fresh random salt+nonce per message, from /dev/urandom.
 *
 * Text-only output (base64url, no '+' '/' '='), so it's safe in Telegram
 * messages, JSON and shell without escaping.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include "vendor/monocypher.h"

#define MAXIN   4096
#define SALT    16
#define NONCE   24
#define MAC     16
#define KDF_BLOCKS 8192   /* 8 MiB work area — fine on the modem's ~400 MB */
#define KDF_PASSES 3

static const char B64[] =
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";

static size_t b64enc(const uint8_t *in, size_t n, char *out) {
    size_t o = 0; uint32_t v = 0; int bits = 0;
    for (size_t i = 0; i < n; i++) {
        v = (v << 8) | in[i]; bits += 8;
        while (bits >= 6) { bits -= 6; out[o++] = B64[(v >> bits) & 63]; }
    }
    if (bits) out[o++] = B64[(v << (6 - bits)) & 63];
    out[o] = 0;
    return o;
}

static long b64dec(const char *in, uint8_t *out, size_t cap) {
    size_t o = 0; uint32_t v = 0; int bits = 0;
    for (; *in; in++) {
        const char *p = strchr(B64, *in);
        if (!p || !*in) { if (*in == '\n' || *in == '\r' || *in == ' ') continue; return -1; }
        v = (v << 6) | (uint32_t)(p - B64); bits += 6;
        if (bits >= 8) { bits -= 8; if (o >= cap) return -1; out[o++] = (uint8_t)(v >> bits); }
    }
    return (long)o;
}

static int rnd(uint8_t *buf, size_t n) {
    FILE *f = fopen("/dev/urandom", "rb");
    if (!f) return -1;
    size_t r = fread(buf, 1, n, f);
    fclose(f);
    return r == n ? 0 : -1;
}

static size_t read_all(FILE *f, char *buf, size_t cap) {
    size_t n = fread(buf, 1, cap - 1, f);
    buf[n] = 0;
    while (n && (buf[n-1] == '\n' || buf[n-1] == '\r')) buf[--n] = 0;
    return n;
}

static void derive(uint8_t key[32], const char *pass, size_t plen, const uint8_t salt[SALT]) {
    void *work = malloc((size_t)KDF_BLOCKS * 1024);
    if (!work) { fprintf(stderr, "revpn-seal: out of memory\n"); exit(2); }
    crypto_argon2_config cfg = { CRYPTO_ARGON2_I, KDF_BLOCKS, KDF_PASSES, 1 };
    crypto_argon2_inputs in  = { (const uint8_t *)pass, salt, (uint32_t)plen, SALT };
    crypto_argon2(key, 32, work, cfg, in, crypto_argon2_no_extras);
    crypto_wipe(work, (size_t)KDF_BLOCKS * 1024);
    free(work);
}

int main(int argc, char **argv) {
    if (argc != 4 || (strcmp(argv[1], "enc") && strcmp(argv[1], "dec"))) {
        fprintf(stderr, "usage: revpn-seal enc|dec KEYFILE LABEL  (stdin -> stdout)\n");
        return 2;
    }
    static char pass[512], ad[256], in[MAXIN * 2];
    static uint8_t raw[MAXIN * 2], buf[MAXIN * 2];
    uint8_t key[32];

    FILE *kf = fopen(argv[2], "rb");
    if (!kf) { fprintf(stderr, "revpn-seal: cannot read keyfile\n"); return 2; }
    char *nl; size_t plen;
    if (!fgets(pass, sizeof pass, kf)) pass[0] = 0;
    fclose(kf);
    if ((nl = strpbrk(pass, "\r\n"))) *nl = 0;
    plen = strlen(pass);
    if (plen < 8) { fprintf(stderr, "revpn-seal: passphrase must be >= 8 chars\n"); return 2; }

    int adlen = snprintf(ad, sizeof ad, "revpn-tg/1|%s", argv[3]);
    if (adlen < 0 || (size_t)adlen >= sizeof ad) return 2;

    size_t n = read_all(stdin, in, sizeof in);

    if (!strcmp(argv[1], "enc")) {
        if (n > MAXIN) { fprintf(stderr, "revpn-seal: input too long\n"); return 2; }
        uint8_t *salt = raw, *nonce = raw + SALT, *mac = raw + SALT + NONCE,
                *ct = raw + SALT + NONCE + MAC;
        if (rnd(raw, SALT + NONCE)) { fprintf(stderr, "revpn-seal: no randomness\n"); return 2; }
        derive(key, pass, plen, salt);
        crypto_aead_lock(ct, mac, key, nonce, (uint8_t *)ad, (size_t)adlen, (uint8_t *)in, n);
        crypto_wipe(key, sizeof key);
        static char out[MAXIN * 3];
        b64enc(raw, SALT + NONCE + MAC + n, out);
        printf("s1.%s\n", out);
        return 0;
    }

    /* dec */
    if (strncmp(in, "s1.", 3)) return 1;
    long r = b64dec(in + 3, raw, sizeof raw);
    if (r < SALT + NONCE + MAC) return 1;
    size_t ctn = (size_t)r - SALT - NONCE - MAC;
    derive(key, pass, plen, raw);
    int bad = crypto_aead_unlock(buf, raw + SALT + NONCE, key, raw + SALT, (uint8_t *)ad,
                                 (size_t)adlen, raw + SALT + NONCE + MAC, ctn);
    crypto_wipe(key, sizeof key);
    crypto_wipe(pass, sizeof pass);
    if (bad) return 1;                 /* wrong passphrase, wrong label, or tampered */
    fwrite(buf, 1, ctn, stdout);
    putchar('\n');
    return 0;
}
