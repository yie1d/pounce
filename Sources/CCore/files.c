// 文件索引的热点：批量读目录、位图、子串 / 子序列扫描。
// 读目录的缓冲区解析照 oil-find（MIT）coilfind.c 的 sift_read_dir。
#include "ccore.h"
#include <errno.h>
#include <string.h>
#include <sys/attr.h>
#include <sys/vnode.h>
#include <unistd.h>

static size_t align4(size_t n) { return (n + 3) & ~(size_t)3; }

int sou_read_dir(int fd, void *buf, size_t buf_size, sou_dirent *out, int out_cap) {
    struct attrlist al = {0};
    al.bitmapcount = ATTR_BIT_MAP_COUNT;
    al.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_NAME | ATTR_CMN_ERROR | ATTR_CMN_DEVID |
                    ATTR_CMN_OBJTYPE | ATTR_CMN_MODTIME | ATTR_CMN_FLAGS;
    al.fileattr = ATTR_FILE_DATALENGTH;
    int n;
    do { n = getattrlistbulk(fd, &al, buf, buf_size, 0); } while (n < 0 && errno == EINTR);
    if (n <= 0) return n;
    if (n > out_cap) { errno = ENOBUFS; return -1; }
    uint8_t *cur = buf, *limit = cur + buf_size;
    for (int k = 0; k < n; k++) {
        if (cur + sizeof(uint32_t) > limit) { errno = EIO; return -1; }
        uint32_t length;
        memcpy(&length, cur, 4);
        if (length < 8 || cur + length > limit) { errno = EIO; return -1; }
        uint8_t *end = cur + length, *p = cur + 4;
        attribute_set_t got = {0};
        if (p + sizeof(got) > end) { errno = EIO; return -1; }
        memcpy(&got, p, sizeof(got));
        p += sizeof(got);
        sou_dirent e = {0};
#define TAKE(dst, sz) do { if (p + (sz) > end) { errno = EIO; return -1; } memcpy(&(dst), p, (sz)); p += align4(sz); } while (0)
        // ERROR 紧跟在 RETURNED_ATTRS 后面
        if (got.commonattr & ATTR_CMN_ERROR) TAKE(e.error, sizeof(int32_t));
        if (got.commonattr & ATTR_CMN_NAME) {
            attrreference_t ref;
            uint8_t *refp = p;
            TAKE(ref, sizeof(ref));
            uint8_t *str = refp + ref.attr_dataoffset;
            if (str < cur || str >= end) { errno = EIO; return -1; }
            e.name = (const char *)str;
            e.name_len = (uint32_t)strnlen((const char *)str, (size_t)(end - str));
        }
        if (got.commonattr & ATTR_CMN_DEVID) { dev_t v; TAKE(v, sizeof(v)); e.dev = v; }
        if (got.commonattr & ATTR_CMN_OBJTYPE) {
            fsobj_type_t v; TAKE(v, sizeof(v));
            e.type = v == VDIR ? 1 : v == VLNK ? 2 : v == VREG ? 0 : 3;
        }
        if (got.commonattr & ATTR_CMN_MODTIME) { struct timespec v; TAKE(v, sizeof(v)); e.mtime = v.tv_sec; }
        if (got.commonattr & ATTR_CMN_FLAGS) TAKE(e.bsd_flags, sizeof(uint32_t));
        if (got.fileattr & ATTR_FILE_DATALENGTH) TAKE(e.size, sizeof(uint64_t));
#undef TAKE
        out[k] = e;
        cur = end;
    }
    return n;
}

static inline int bag_bit(uint8_t c) {
    if (c >= 'a' && c <= 'z') return c - 'a';
    if (c >= 'A' && c <= 'Z') return c - 'A';
    if (c >= '0' && c <= '9') return 26 + c - '0';
    switch (c) {
    case '.': return 36;
    case '-': return 37;
    case '_': return 38;
    case ' ': return 39;
    }
    if (c >= 0x80) return 40 + (c % 23);   // 40..62
    return 63;
}

uint64_t sou_bag(const uint8_t *s, size_t n) {
    uint64_t b = 0;
    for (size_t i = 0; i < n; i++) b |= (uint64_t)1 << bag_bit(s[i]);
    return b;
}

uint64_t sou_entry_hash(uint32_t parent, const uint8_t *name, size_t len) {
    uint64_t h = UINT64_C(0xcbf29ce484222325);
    for (unsigned i = 0; i < 4; i++) h = (h ^ ((parent >> (8 * i)) & 255)) * UINT64_C(0x100000001b3);
    for (size_t i = 0; i < len; i++) h = (h ^ name[i]) * UINT64_C(0x100000001b3);
    return h;
}

// 短串上比 memmem 快：先比首字节再 memcmp
static inline const uint8_t *find(const uint8_t *s, size_t len, const uint8_t *n, size_t nlen) {
    if (len < nlen) return NULL;
    const uint8_t c0 = n[0];
    const uint8_t *end = s + len - nlen + 1;
    for (const uint8_t *p = s; p < end; p++)
        if (*p == c0 && memcmp(p + 1, n + 1, nlen - 1) == 0) return p;
    return NULL;
}

static inline int is_alnum(uint8_t c) {
    return (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c >= 0x80;
}

size_t sou_find_substr(const uint8_t *folded, const uint32_t *off, const uint64_t *bag, const uint8_t *flags,
                       uint32_t begin, uint32_t end, uint8_t skip_mask, uint8_t need_mask,
                       const uint8_t *needle, size_t nlen, uint64_t qbag,
                       uint32_t *out_ids, uint8_t *out_tier, size_t cap) {
    size_t k = 0;
    if (nlen == 0) return 0;
    for (uint32_t i = begin; i < end && k < cap; i++) {
        uint8_t f = flags[i];
        if ((f & skip_mask) || (f & need_mask) != need_mask) continue;
        if ((bag[i] & qbag) != qbag) continue;
        const uint8_t *s = folded + off[i];
        size_t len = off[i + 1] - off[i] - 1;   // 去掉 0 分隔
        if (len < nlen) continue;
        const uint8_t *p = find(s, len, needle, nlen);
        if (!p) continue;
        size_t pos = (size_t)(p - s);
        uint8_t tier = 0;
        if (pos == 0) {
            // 名字去掉最后一个扩展名后和查询一样
            int exact = len == nlen || (s[nlen] == '.' && memchr(s + nlen + 1, '.', len - nlen - 1) == NULL);
            tier = exact ? 3 : 2;
        } else {
            // 任何一次出现在词首就算词首
            for (const uint8_t *q = p; q; ) {
                size_t qp = (size_t)(q - s);
                if (qp == 0 || !is_alnum(s[qp - 1])) { tier = 1; break; }
                if (qp + 1 + nlen > len) break;
                q = find(q + 1, len - qp - 1, needle, nlen);
            }
        }
        out_ids[k] = i;
        out_tier[k] = tier;
        k++;
    }
    return k;
}

size_t sou_find_subseq(const uint8_t *folded, const uint32_t *off, const uint64_t *bag, const uint8_t *flags,
                       uint32_t begin, uint32_t end, uint8_t skip_mask, uint8_t need_mask,
                       const uint8_t *needle, size_t nlen, uint64_t qbag,
                       uint32_t *out_ids, size_t cap) {
    size_t k = 0;
    if (nlen == 0) return 0;
    for (uint32_t i = begin; i < end && k < cap; i++) {
        uint8_t f = flags[i];
        if ((f & skip_mask) || (f & need_mask) != need_mask) continue;
        if ((bag[i] & qbag) != qbag) continue;
        const uint8_t *s = folded + off[i];
        size_t len = off[i + 1] - off[i] - 1;
        if (len < nlen) continue;
        size_t j = 0;
        for (size_t x = 0; x < len && j < nlen; x++) if (s[x] == needle[j]) j++;
        if (j == nlen) out_ids[k++] = i;
    }
    return k;
}
