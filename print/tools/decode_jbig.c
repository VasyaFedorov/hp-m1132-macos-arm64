/* SPDX-License-Identifier: GPL-2.0-or-later */
#include <stdio.h>
#include "jbig.h"

int
main(void)
{
    struct jbg_dec_state decoder;
    unsigned char buffer[65536];
    int result = JBG_EAGAIN;
    jbg_dec_init(&decoder);
    jbg_dec_maxsize(&decoder, 5120, 8400);
    while (result == JBG_EAGAIN)
    {
        size_t length = fread(buffer, 1, sizeof(buffer), stdin);
        if (length == 0)
            break;
        result = jbg_dec_in(&decoder, buffer, length, NULL);
    }
    if (result != JBG_EOK || jbg_dec_getplanes(&decoder) != 1)
    {
        fprintf(stderr, "Invalid monochrome JBIG image: %s\n", jbg_strerror(result));
        jbg_dec_free(&decoder);
        return 1;
    }
    printf("P4\n%lu %lu\n", jbg_dec_getwidth(&decoder), jbg_dec_getheight(&decoder));
    size_t size = jbg_dec_getsize(&decoder);
    int ok = fwrite(jbg_dec_getimage(&decoder, 0), 1, size, stdout) == size;
    jbg_dec_free(&decoder);
    return ok && fflush(stdout) == 0 ? 0 : 1;
}
