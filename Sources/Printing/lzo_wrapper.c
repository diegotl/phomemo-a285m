#include <stddef.h>
#include <lzo/lzo1x.h>

int a285m_lzo_init(void) {
    return lzo_init();
}

int a285m_lzo_compress(const unsigned char *src, size_t src_len,
                       unsigned char *dst, size_t *dst_len) {
    static unsigned char wrkmem[LZO1X_1_MEM_COMPRESS];
    return lzo1x_1_compress(src, src_len, dst, dst_len, wrkmem);
}
