#pragma once
#include <stddef.h>
#include <stdint.h>

/* See frontend-core/src/ffi.rs. Input is only read during the call. Results are freed with calco_free; a
   null `data` means the input was unreadable. */
typedef struct CalCoHandle CalCoHandle;
typedef struct {
    uint8_t *_Nullable data;
    size_t len;
    size_t capacity;
} CalCoBytes;

CalCoHandle *_Nonnull calco_new(void);
void calco_drop(CalCoHandle *_Nonnull handle);
CalCoBytes calco_update(const CalCoHandle *_Nonnull handle, const uint8_t *_Nonnull data, size_t len);
CalCoBytes calco_resolve(const CalCoHandle *_Nonnull handle, uint32_t id, const uint8_t *_Nonnull data, size_t len);
CalCoBytes calco_view(const CalCoHandle *_Nonnull handle);
void calco_free(CalCoBytes bytes);
