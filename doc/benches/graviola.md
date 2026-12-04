# Graviola 0.4.6 benchmarks

- Source: <https://github.com/ctz/graviola/tree/v/0.4.6>
- Commit `8e9010ad7c46e36ef7c3226edefd2db7920ca94b`
- Date: 2026-12-04
- nixpkgs: `release-26.05 rev=3457b69ac4aba6d9ea9a743370af160fb502db29`

```
$ nix-shell -p openssl -p pkg-config
$ cargo bench -p graviola-bench
```

| Host      | CPU                 | Max MHz reported by lscpu |
| --------- | ------------------- | ------------------------: |
| sauna     | Intel Xeon E-2176G  |                      4700 |
| phlipdesk | Intel Core i7-8700K |                      4800 |


### Dependency versions

Versions below are from `Cargo.lock` at the benchmark commit.

| Backend               | Crates                                                   |
| --------------------- | -------------------------------------------------------- |
| ring                  | ring 0.17.14                                             |
| AWS-LC                | aws-lc-rs 1.18.2 (non-FIPS), aws-lc-sys 0.46.0           |
| dalek                 | ed25519-dalek 3.0.0, x25519-dalek 3.0.0                  |
| libcrux               | libcrux-ml-kem 0.0.11                                    |
| RustCrypto AEAD       | aes-gcm 0.11.1, chacha20poly1305 0.11.0                  |
| RustCrypto public key | ml-kem 0.3.3, p256 0.14.0, p384 0.14.0, rsa 0.10.0-rc.19 |
| RustCrypto hash/MAC   | hmac 0.13.0, sha2 0.11.1, sha3 0.12.0, shake 0.1.0       |


### Summary

- `phlipdesk` leads all 173 paired measurements. Gains range from 4.6% for
  `ring` AES-128-GCM at 16 KB to 39.7% for `graviola` ChaCha20-Poly1305 at 16
  KB. `graviola` ChaCha20-Poly1305 at 2 KB also gains 37.8%.
- `graviola` wins 48 of 92 host/bench comparisons, including every ML-KEM-768,
  P-384, SHA3-256, SHAKE128, X25519, and XChaCha20-Poly1305 comparison. In the
  combined ML-KEM-768 bench it delivers 1.82x the runner-up's throughput on
  `sauna` and 1.85x on `phlipdesk`.
- `ring` or `aws-lc-rs` lead every AES-GCM comparison at 2 KB and above, and
  every standalone SHA-2 and HMAC comparison.


### Reading the results

Throughput and latency use Criterion point estimates. Throughput is calculated
from latency and the benchmark's byte or element count. Byte throughput uses
MiB/s. HMAC uses operations per second. SHAKE128 uses iterations per second
(`Kiter/s`), with 128 B input and 8 KiB output per iteration. The ML-KEM-768
combined bench includes keygen, encapsulation key encode/decode, encapsulation,
and decapsulation.

Bold markers identify the highest throughput before rounding. `(*)` marks a win
on both hosts, `(*S)` on `sauna`, and `(*P)` on `phlipdesk`. Gain is
`phlipdesk` vs. `sauna`, calculated as `(sauna latency / phlipdesk latency - 1) *
100`. The tables omit outlier counts and confidence intervals. Small
differences are point-estimate rankings. Compiler version, build flags, CPU
tuning, and host load during these runs are unrecorded.


## AES-GCM

| Bench            | Backend            | sauna MiB/s | phlipdesk MiB/s | sauna us | phlipdesk us |   Gain |
| ---------------- | ------------------ | ----------: | --------------: | -------: | -----------: | -----: |
| aes128-gcm 32 B  | ring               |      374.00 |          411.24 |   0.0816 |       0.0742 | +10.0% |
| aes128-gcm 32 B  | aws-lc-rs          |      302.45 |          338.62 |   0.1009 |       0.0901 | +12.0% |
| aes128-gcm 32 B  | rustcrypto         |      273.53 |          308.37 |   0.1116 |       0.0990 | +12.7% |
| aes128-gcm 32 B  | graviola **(*)**   |      375.73 |          415.86 |   0.0812 |       0.0734 | +10.7% |
| aes128-gcm 2 KB  | ring **(*)**       |     4391.61 |         4765.33 |   0.4447 |       0.4099 |  +8.5% |
| aes128-gcm 2 KB  | aws-lc-rs          |     4212.41 |         4658.32 |   0.4637 |       0.4193 | +10.6% |
| aes128-gcm 2 KB  | rustcrypto         |     1760.21 |         1939.75 |   1.1096 |       1.0069 | +10.2% |
| aes128-gcm 2 KB  | graviola           |     3238.10 |         3588.34 |   0.6032 |       0.5443 | +10.8% |
| aes128-gcm 8 KB  | ring **(*S)**      |     5434.78 |         5979.04 |   1.4375 |       1.3066 | +10.0% |
| aes128-gcm 8 KB  | aws-lc-rs **(*P)** |     5421.58 |         5979.30 |   1.4410 |       1.3066 | +10.3% |
| aes128-gcm 8 KB  | rustcrypto         |     1880.90 |         2065.09 |   4.1536 |       3.7831 |  +9.8% |
| aes128-gcm 8 KB  | graviola           |     3641.51 |         4001.03 |   2.1454 |       1.9526 |  +9.9% |
| aes128-gcm 16 KB | ring **(*S)**      |     5683.89 |         5947.95 |   2.7490 |       2.6270 |  +4.6% |
| aes128-gcm 16 KB | aws-lc-rs **(*P)** |     5574.58 |         5994.34 |   2.8029 |       2.6066 |  +7.5% |
| aes128-gcm 16 KB | rustcrypto         |     1896.17 |         2075.93 |   8.2403 |       7.5267 |  +9.5% |
| aes128-gcm 16 KB | graviola           |     3672.06 |         3970.24 |   4.2551 |       3.9355 |  +8.1% |
| aes256-gcm 32 B  | ring **(*P)**      |      318.99 |          391.12 |   0.0957 |       0.0780 | +22.6% |
| aes256-gcm 32 B  | aws-lc-rs          |      288.75 |          319.30 |   0.1057 |       0.0956 | +10.6% |
| aes256-gcm 32 B  | rustcrypto         |      262.02 |          289.86 |   0.1165 |       0.1053 | +10.6% |
| aes256-gcm 32 B  | graviola **(*S)**  |      345.88 |          381.86 |   0.0882 |       0.0799 | +10.4% |
| aes256-gcm 2 KB  | ring **(*)**       |     3484.74 |         3823.87 |   0.5605 |       0.5108 |  +9.7% |
| aes256-gcm 2 KB  | aws-lc-rs          |     3362.24 |         3705.05 |   0.5809 |       0.5272 | +10.2% |
| aes256-gcm 2 KB  | rustcrypto         |     1559.88 |         1711.42 |   1.2521 |       1.1412 |  +9.7% |
| aes256-gcm 2 KB  | graviola           |     2703.29 |         2978.30 |   0.7225 |       0.6558 | +10.2% |
| aes256-gcm 8 KB  | ring **(*S)**      |     4165.56 |         4477.32 |   1.8755 |       1.7449 |  +7.5% |
| aes256-gcm 8 KB  | aws-lc-rs **(*P)** |     4118.78 |         4515.40 |   1.8968 |       1.7302 |  +9.6% |
| aes256-gcm 8 KB  | rustcrypto         |     1653.19 |         1816.18 |   4.7257 |       4.3016 |  +9.9% |
| aes256-gcm 8 KB  | graviola           |     2985.63 |         3267.70 |   2.6167 |       2.3908 |  +9.4% |
| aes256-gcm 16 KB | ring **(*)**       |     4260.40 |         4686.70 |   3.6675 |       3.3339 | +10.0% |
| aes256-gcm 16 KB | aws-lc-rs          |     4199.59 |         4641.82 |   3.7206 |       3.3661 | +10.5% |
| aes256-gcm 16 KB | rustcrypto         |     1681.43 |         1847.45 |   9.2927 |       8.4576 |  +9.9% |
| aes256-gcm 16 KB | graviola           |     2969.69 |         3320.20 |   5.2615 |       4.7060 | +11.8% |

## ChaCha20-Poly1305

| Bench                   | Backend          | sauna MiB/s | phlipdesk MiB/s | sauna us | phlipdesk us |   Gain |
| ----------------------- | ---------------- | ----------: | --------------: | -------: | -----------: | -----: |
| chacha20poly1305 32 B   | ring **(*)**     |      215.76 |          245.50 |   0.1414 |       0.1243 | +13.8% |
| chacha20poly1305 32 B   | aws-lc-rs        |      203.60 |          226.02 |   0.1499 |       0.1350 | +11.0% |
| chacha20poly1305 32 B   | rustcrypto       |       25.50 |           28.05 |   1.1967 |       1.0879 | +10.0% |
| chacha20poly1305 32 B   | graviola         |      128.08 |          141.60 |   0.2383 |       0.2155 | +10.6% |
| chacha20poly1305 2 KB   | ring **(*)**     |     1940.90 |         2156.35 |   1.0063 |       0.9058 | +11.1% |
| chacha20poly1305 2 KB   | aws-lc-rs        |     1921.23 |         2115.02 |   1.0166 |       0.9235 | +10.1% |
| chacha20poly1305 2 KB   | rustcrypto       |      748.18 |          831.10 |   2.6105 |       2.3501 | +11.1% |
| chacha20poly1305 2 KB   | graviola         |      920.24 |         1268.15 |   2.1224 |       1.5401 | +37.8% |
| chacha20poly1305 16 KB  | ring **(*)**     |     2321.38 |         2525.07 |   6.7309 |       6.1879 |  +8.8% |
| chacha20poly1305 16 KB  | aws-lc-rs        |     2287.67 |         2522.36 |   6.8301 |       6.1946 | +10.3% |
| chacha20poly1305 16 KB  | rustcrypto       |     1223.28 |         1349.72 |  12.7730 |      11.5765 | +10.3% |
| chacha20poly1305 16 KB  | graviola         |      987.05 |         1378.95 |  15.8300 |      11.3311 | +39.7% |
| xchacha20poly1305 32 B  | rustcrypto       |       23.83 |           26.09 |   1.2808 |       1.1696 |  +9.5% |
| xchacha20poly1305 32 B  | graviola **(*)** |      100.17 |          110.21 |   0.3047 |       0.2769 | +10.0% |
| xchacha20poly1305 2 KB  | rustcrypto       |      728.94 |          804.23 |   2.6794 |       2.4286 | +10.3% |
| xchacha20poly1305 2 KB  | graviola **(*)** |     1101.03 |         1213.55 |   1.7739 |       1.6094 | +10.2% |
| xchacha20poly1305 16 KB | rustcrypto       |     1216.81 |         1341.50 |  12.8410 |      11.6474 | +10.2% |
| xchacha20poly1305 16 KB | graviola **(*)** |     1253.91 |         1379.26 |  12.4610 |      11.3285 | +10.0% |

## Ed25519

| Bench          | Backend           | sauna Kelem/s | phlipdesk Kelem/s | sauna us | phlipdesk us |   Gain |
| -------------- | ----------------- | ------------: | ----------------: | -------: | -----------: | -----: |
| ed25519-keygen | ring              |         44.71 |             49.77 |  22.3660 |      20.0941 | +11.3% |
| ed25519-keygen | aws-lc-rs         |         77.15 |             84.35 |  12.9620 |      11.8560 |  +9.3% |
| ed25519-keygen | dalek             |         65.15 |             72.26 |  15.3500 |      13.8398 | +10.9% |
| ed25519-keygen | graviola **(*)**  |        144.87 |            159.32 |   6.9027 |       6.2766 | +10.0% |
| ed25519-verify | ring              |         24.84 |             27.44 |  40.2650 |      36.4448 | +10.5% |
| ed25519-verify | aws-lc-rs         |         32.08 |             35.28 |  31.1680 |      28.3445 | +10.0% |
| ed25519-verify | dalek **(*P)**    |         32.37 |             39.95 |  30.8910 |      25.0315 | +23.4% |
| ed25519-verify | graviola **(*S)** |         34.78 |             38.30 |  28.7500 |      26.1073 | +10.1% |
| ed25519-sign   | ring              |         45.38 |             50.23 |  22.0340 |      19.9078 | +10.7% |
| ed25519-sign   | aws-lc-rs         |        135.11 |            146.36 |   7.4015 |       6.8327 |  +8.3% |
| ed25519-sign   | dalek             |         61.96 |             68.84 |  16.1390 |      14.5255 | +11.1% |
| ed25519-sign   | graviola **(*)**  |        141.75 |            155.92 |   7.0547 |       6.4134 | +10.0% |

## HMAC

| Bench            | Backend      | sauna Kelem/s | phlipdesk Kelem/s | sauna us | phlipdesk us |   Gain |
| ---------------- | ------------ | ------------: | ----------------: | -------: | -----------: | -----: |
| hmac-sha256 32 B | ring **(*)** |       1589.40 |           1782.47 |   0.6292 |       0.5610 | +12.1% |
| hmac-sha256 32 B | aws-lc-rs    |       1408.93 |           1549.00 |   0.7098 |       0.6456 |  +9.9% |
| hmac-sha256 32 B | rustcrypto   |        998.50 |           1094.90 |   1.0015 |       0.9133 |  +9.7% |
| hmac-sha256 32 B | graviola     |        818.20 |            902.28 |   1.2222 |       1.1083 | +10.3% |
| hmac-sha256 2 KB | ring **(*)** |        210.50 |            231.28 |   4.7506 |       4.3237 |  +9.9% |
| hmac-sha256 2 KB | aws-lc-rs    |        200.13 |            227.17 |   4.9968 |       4.4019 | +13.5% |
| hmac-sha256 2 KB | rustcrypto   |        114.59 |            127.33 |   8.7270 |       7.8535 | +11.1% |
| hmac-sha256 2 KB | graviola     |         95.98 |            105.51 |  10.4190 |       9.4780 |  +9.9% |
| hmac-sha384 32 B | ring **(*)** |       1237.78 |           1358.93 |   0.8079 |       0.7359 |  +9.8% |
| hmac-sha384 32 B | aws-lc-rs    |       1104.06 |           1215.51 |   0.9058 |       0.8227 | +10.1% |
| hmac-sha384 32 B | rustcrypto   |        909.34 |            998.16 |   1.0997 |       1.0018 |  +9.8% |
| hmac-sha384 32 B | graviola     |       1029.80 |           1141.30 |   0.9711 |       0.8762 | +10.8% |
| hmac-sha384 2 KB | ring **(*)** |        271.50 |            299.75 |   3.6832 |       3.3361 | +10.4% |
| hmac-sha384 2 KB | aws-lc-rs    |        264.10 |            291.79 |   3.7864 |       3.4272 | +10.5% |
| hmac-sha384 2 KB | rustcrypto   |        196.48 |            216.17 |   5.0897 |       4.6260 | +10.0% |
| hmac-sha384 2 KB | graviola     |        221.93 |            244.16 |   4.5059 |       4.0957 | +10.0% |

## ML-KEM-768

| Bench             | Backend          | sauna Kelem/s | phlipdesk Kelem/s | sauna us | phlipdesk us |   Gain |
| ----------------- | ---------------- | ------------: | ----------------: | -------: | -----------: | -----: |
| mlkem768-keygen   | aws-lc-rs        |         51.67 |             56.38 |  19.3530 |      17.7362 |  +9.1% |
| mlkem768-keygen   | libcrux-ml-kem   |         46.57 |             51.09 |  21.4720 |      19.5721 |  +9.7% |
| mlkem768-keygen   | rustcrypto       |         26.15 |             29.15 |  38.2430 |      34.3003 | +11.5% |
| mlkem768-keygen   | graviola **(*)** |         92.28 |            101.93 |  10.8370 |       9.8107 | +10.5% |
| mlkem768-encaps   | aws-lc-rs        |         50.28 |             55.36 |  19.8900 |      18.0634 | +10.1% |
| mlkem768-encaps   | libcrux-ml-kem   |         52.87 |             57.97 |  18.9140 |      17.2503 |  +9.6% |
| mlkem768-encaps   | rustcrypto       |         26.60 |             29.31 |  37.5930 |      34.1182 | +10.2% |
| mlkem768-encaps   | graviola **(*)** |         84.95 |             93.01 |  11.7710 |      10.7514 |  +9.5% |
| mlkem768-decaps   | aws-lc-rs        |         59.61 |             65.59 |  16.7750 |      15.2462 | +10.0% |
| mlkem768-decaps   | libcrux-ml-kem   |         50.06 |             55.18 |  19.9760 |      18.1240 | +10.2% |
| mlkem768-decaps   | rustcrypto       |         23.87 |             26.47 |  41.8870 |      37.7789 | +10.9% |
| mlkem768-decaps   | graviola **(*)** |        132.37 |            145.41 |   7.5543 |       6.8770 |  +9.8% |
| mlkem768-combined | aws-lc-rs        |         17.79 |             19.35 |  56.2010 |      51.6710 |  +8.8% |
| mlkem768-combined | libcrux-ml-kem   |         16.57 |             18.20 |  60.3440 |      54.9408 |  +9.8% |
| mlkem768-combined | rustcrypto       |          8.02 |              8.89 | 124.6900 |     112.4864 | +10.8% |
| mlkem768-combined | graviola **(*)** |         32.46 |             35.87 |  30.8070 |      27.8787 | +10.5% |

## P-256

| Bench             | Backend           | sauna Kelem/s | phlipdesk Kelem/s | sauna us | phlipdesk us |   Gain |
| ----------------- | ----------------- | ------------: | ----------------: | -------: | -----------: | -----: |
| p256-ecdh         | ring **(*S)**     |         20.16 |             22.13 |  49.6140 |      45.1906 |  +9.8% |
| p256-ecdh         | aws-lc-rs         |         18.75 |             20.64 |  53.3310 |      48.4427 | +10.1% |
| p256-ecdh         | p256-rustcrypto   |          2.31 |              2.53 | 433.1200 |     394.5172 |  +9.8% |
| p256-ecdh         | graviola **(*P)** |         20.12 |             22.47 |  49.7030 |      44.5093 | +11.7% |
| p256-keygen       | ring              |         97.90 |            108.44 |  10.2140 |       9.2215 | +10.8% |
| p256-keygen       | aws-lc-rs         |         69.23 |             77.48 |  14.4450 |      12.9067 | +11.9% |
| p256-keygen       | p256-rustcrypto   |         10.56 |             11.60 |  94.7220 |      86.1931 |  +9.9% |
| p256-keygen       | graviola **(*)**  |        108.31 |            120.81 |   9.2324 |       8.2777 | +11.5% |
| p256-ecdsa-verify | ring              |         21.65 |             23.97 |  46.1840 |      41.7192 | +10.7% |
| p256-ecdsa-verify | aws-lc-rs         |         22.00 |             24.30 |  45.4450 |      41.1580 | +10.4% |
| p256-ecdsa-verify | rustcrypto        |          2.70 |              3.00 | 370.2200 |     333.6537 | +11.0% |
| p256-ecdsa-verify | graviola **(*)**  |         22.72 |             25.09 |  44.0190 |      39.8537 | +10.5% |
| p256-ecdsa-sign   | ring **(*)**      |         64.43 |             70.59 |  15.5210 |      14.1671 |  +9.6% |
| p256-ecdsa-sign   | aws-lc-rs         |         47.33 |             53.11 |  21.1280 |      18.8274 | +12.2% |
| p256-ecdsa-sign   | rustcrypto        |          9.20 |             10.13 | 108.7100 |      98.7618 | +10.1% |
| p256-ecdsa-sign   | graviola          |         48.25 |             52.76 |  20.7240 |      18.9551 |  +9.3% |

## P-384

| Bench             | Backend          | sauna Kelem/s | phlipdesk Kelem/s |  sauna us | phlipdesk us |   Gain |
| ----------------- | ---------------- | ------------: | ----------------: | --------: | -----------: | -----: |
| p384-ecdh         | ring             |          1.49 |              1.65 |  671.6200 |     605.5569 | +10.9% |
| p384-ecdh         | aws-lc-rs        |          5.47 |              6.01 |  182.7300 |     166.3585 |  +9.8% |
| p384-ecdh         | p384-rustcrypto  |          0.76 |              0.84 | 1318.0000 |    1186.3227 | +11.1% |
| p384-ecdh         | graviola **(*)** |          5.93 |              6.53 |  168.6000 |     153.0797 | +10.1% |
| p384-keygen       | ring             |          2.99 |              3.30 |  333.9200 |     303.2496 | +10.1% |
| p384-keygen       | aws-lc-rs        |         18.31 |             20.08 |   54.6260 |      49.8101 |  +9.7% |
| p384-keygen       | p384-rustcrypto  |          3.70 |              4.09 |  270.0900 |     244.7819 | +10.3% |
| p384-keygen       | graviola **(*)** |         25.36 |             27.87 |   39.4250 |      35.8780 |  +9.9% |
| p384-ecdsa-verify | ring             |          1.53 |              1.70 |  652.8100 |     587.4004 | +11.1% |
| p384-ecdsa-verify | aws-lc-rs        |          5.42 |              6.02 |  184.3400 |     166.0856 | +11.0% |
| p384-ecdsa-verify | rustcrypto       |          0.88 |              0.97 | 1133.2000 |    1034.0606 |  +9.6% |
| p384-ecdsa-verify | graviola **(*)** |          6.25 |              6.87 |  159.8900 |     145.5596 |  +9.8% |
| p384-ecdsa-sign   | ring             |          2.78 |              3.07 |  360.2900 |     326.0918 | +10.5% |
| p384-ecdsa-sign   | aws-lc-rs        |         11.54 |             12.71 |   86.6260 |      78.6945 | +10.1% |
| p384-ecdsa-sign   | rustcrypto       |          3.47 |              3.81 |  288.1000 |     262.5998 |  +9.7% |
| p384-ecdsa-sign   | graviola **(*)** |         19.70 |             21.56 |   50.7730 |      46.3862 |  +9.5% |

## RSA-2048 PKCS#1 SHA-256

| Bench                       | Backend           | sauna Kelem/s | phlipdesk Kelem/s |  sauna us | phlipdesk us |   Gain |
| --------------------------- | ----------------- | ------------: | ----------------: | --------: | -----------: | -----: |
| rsa2048-pkcs1-sha256-sign   | ring **(*P)**     |          2.12 |              2.41 |  471.8000 |     414.0934 | +13.9% |
| rsa2048-pkcs1-sha256-sign   | aws-lc-rs         |          2.12 |              2.35 |  472.3200 |     425.8184 | +10.9% |
| rsa2048-pkcs1-sha256-sign   | rustcrypto        |          0.55 |              0.60 | 1820.2000 |    1671.9073 |  +8.9% |
| rsa2048-pkcs1-sha256-sign   | graviola **(*S)** |          2.12 |              2.33 |  470.7500 |     428.8555 |  +9.8% |
| rsa2048-pkcs1-sha256-verify | ring              |         57.14 |             63.33 |   17.5020 |      15.7891 | +10.8% |
| rsa2048-pkcs1-sha256-verify | aws-lc-rs         |         62.00 |             67.47 |   16.1280 |      14.8215 |  +8.8% |
| rsa2048-pkcs1-sha256-verify | rustcrypto        |         10.73 |             11.74 |   93.1700 |      85.1931 |  +9.4% |
| rsa2048-pkcs1-sha256-verify | graviola **(*)**  |         72.41 |             79.72 |   13.8110 |      12.5434 | +10.1% |

## SHA-2

| Bench        | Backend            | sauna MiB/s | phlipdesk MiB/s | sauna us | phlipdesk us |   Gain |
| ------------ | ------------------ | ----------: | --------------: | -------: | -----------: | -----: |
| sha256 32 B  | ring **(*)**       |      182.65 |          203.30 |   0.1671 |       0.1501 | +11.3% |
| sha256 32 B  | aws-lc-rs          |      159.25 |          177.51 |   0.1916 |       0.1719 | +11.5% |
| sha256 32 B  | rustcrypto         |      121.18 |          132.11 |   0.2518 |       0.2310 |  +9.0% |
| sha256 32 B  | graviola           |       97.71 |          107.38 |   0.3123 |       0.2842 |  +9.9% |
| sha256 8 KB  | ring **(*)**       |      472.51 |          519.33 |  16.5340 |      15.0434 |  +9.9% |
| sha256 8 KB  | aws-lc-rs          |      470.29 |          518.59 |  16.6120 |      15.0650 | +10.3% |
| sha256 8 KB  | rustcrypto         |      254.40 |          279.42 |  30.7100 |      27.9593 |  +9.8% |
| sha256 8 KB  | graviola           |      209.29 |          232.14 |  37.3290 |      33.6548 | +10.9% |
| sha256 64 KB | ring **(*P)**      |      476.66 |          525.55 | 131.1200 |     118.9228 | +10.3% |
| sha256 64 KB | aws-lc-rs **(*S)** |      477.50 |          525.32 | 130.8900 |     118.9761 | +10.0% |
| sha256 64 KB | rustcrypto         |      255.97 |          281.88 | 244.1700 |     221.7243 | +10.1% |
| sha256 64 KB | graviola           |      212.35 |          234.43 | 294.3300 |     266.6085 | +10.4% |
| sha512 32 B  | ring **(*)**       |      143.94 |          158.89 |   0.2120 |       0.1921 | +10.4% |
| sha512 32 B  | aws-lc-rs          |      126.16 |          135.81 |   0.2419 |       0.2247 |  +7.6% |
| sha512 32 B  | rustcrypto         |      109.08 |          119.20 |   0.2798 |       0.2560 |  +9.3% |
| sha512 32 B  | graviola           |      122.54 |          135.20 |   0.2491 |       0.2257 | +10.3% |
| sha512 8 KB  | ring **(*S)**      |      677.93 |          733.38 |  11.5240 |      10.6527 |  +8.2% |
| sha512 8 KB  | aws-lc-rs **(*P)** |      672.27 |          742.03 |  11.6210 |      10.5285 | +10.4% |
| sha512 8 KB  | rustcrypto         |      467.23 |          515.06 |  16.7210 |      15.1681 | +10.2% |
| sha512 8 KB  | graviola           |      542.99 |          598.52 |  14.3880 |      13.0530 | +10.2% |
| sha512 64 KB | ring **(*S)**      |      691.36 |          752.69 |  90.4020 |      83.0361 |  +8.9% |
| sha512 64 KB | aws-lc-rs **(*P)** |      653.49 |          762.47 |  95.6410 |      81.9707 | +16.7% |
| sha512 64 KB | rustcrypto         |      474.20 |          523.48 | 131.8000 |     119.3933 | +10.4% |
| sha512 64 KB | graviola           |      553.34 |          608.97 | 112.9500 |     102.6329 | +10.1% |

## SHA3-256

| Bench          | Backend          | sauna MiB/s | phlipdesk MiB/s | sauna us | phlipdesk us |   Gain |
| -------------- | ---------------- | ----------: | --------------: | -------: | -----------: | -----: |
| sha3-256 32 B  | aws-lc-rs        |       79.23 |           87.76 |   0.3852 |       0.3477 | +10.8% |
| sha3-256 32 B  | rustcrypto       |       76.07 |           83.83 |   0.4012 |       0.3640 | +10.2% |
| sha3-256 32 B  | graviola **(*)** |       95.52 |          105.57 |   0.3195 |       0.2891 | +10.5% |
| sha3-256 8 KB  | aws-lc-rs        |      428.04 |          471.18 |  18.2520 |      16.5807 | +10.1% |
| sha3-256 8 KB  | rustcrypto       |      328.78 |          361.24 |  23.7620 |      21.6267 |  +9.9% |
| sha3-256 8 KB  | graviola **(*)** |      432.85 |          474.50 |  18.0490 |      16.4648 |  +9.6% |
| sha3-256 64 KB | aws-lc-rs        |      436.03 |          479.50 | 143.3400 |     130.3446 | +10.0% |
| sha3-256 64 KB | rustcrypto       |      333.40 |          365.55 | 187.4600 |     170.9751 |  +9.6% |
| sha3-256 64 KB | graviola **(*)** |      440.42 |          482.52 | 141.9100 |     129.5281 |  +9.6% |

## SHAKE128

| Bench    | Backend          | sauna Kiter/s | phlipdesk Kiter/s | sauna us | phlipdesk us |   Gain |
| -------- | ---------------- | ------------: | ----------------: | -------: | -----------: | -----: |
| shake128 | rustcrypto       |         51.83 |             57.18 |  19.2940 |      17.4893 | +10.3% |
| shake128 | graviola **(*)** |         67.83 |             75.00 |  14.7430 |      13.3330 | +10.6% |

## X25519 ECDH

| Bench       | Backend          | sauna Kelem/s | phlipdesk Kelem/s | sauna us | phlipdesk us |   Gain |
| ----------- | ---------------- | ------------: | ----------------: | -------: | -----------: | -----: |
| x25519-ecdh | ring             |         17.78 |             19.53 |  56.2460 |      51.2044 |  +9.8% |
| x25519-ecdh | aws-lc-rs        |         31.22 |             33.99 |  32.0260 |      29.4209 |  +8.9% |
| x25519-ecdh | dalek            |         15.96 |             17.82 |  62.6480 |      56.1122 | +11.6% |
| x25519-ecdh | graviola **(*)** |         38.04 |             41.92 |  26.2910 |      23.8540 | +10.2% |
