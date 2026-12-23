#include <stdbool.h>
#include <stdint.h>

extern int64_t cell_low_word(void);
extern uint64_t cell_high_word(void);
extern uint64_t cell_top_bit(void);
extern uint64_t cell_masks(uint64_t value);

bool cell_host_extrema(int64_t minimum, uint64_t maximum, uint64_t top_bit) {
    if (minimum != INT64_MIN || maximum != UINT64_MAX || top_bit != (UINT64_C(1) << 63)) return false;
    if (cell_low_word() != minimum || cell_high_word() != maximum || cell_top_bit() != top_bit) return false;
    return cell_masks(maximum) == INT64_MAX && cell_masks(top_bit) == 0 && cell_masks(42) == 42;
}
