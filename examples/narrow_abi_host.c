/* A C comparison uses the caller's extension contract. Printing the returned
 * values, or first putting them in narrow locals, can hide an ABI mismatch. */
#include <stdbool.h>
#include <stdint.h>

int8_t cell_signed_byte(void);
int16_t cell_signed_short(void);
uint8_t cell_unsigned_byte(void);
uint16_t cell_unsigned_short(void);
uint8_t cell_octet(void);
bool cell_echo_flag(bool value);

int8_t cell_host_compare(int8_t a, int16_t b, uint8_t c, uint16_t d, uint8_t e, bool f) {
    if (a != INT8_MIN || b != INT16_MIN || c != UINT8_MAX || d != UINT16_MAX || e != 254 || !f) return 1;
    if (cell_signed_byte() != INT8_MIN || cell_signed_short() != INT16_MIN) return 2;
    if (cell_unsigned_byte() != UINT8_MAX || cell_unsigned_short() != UINT16_MAX) return 3;
    if (cell_octet() != 254 || !cell_echo_flag(true) || cell_echo_flag(false)) return 4;
    return -101;
}
