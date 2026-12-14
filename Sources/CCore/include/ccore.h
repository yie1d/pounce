#ifndef POUNCE_CCORE_H
#define POUNCE_CCORE_H
#include <stdint.h>
#include <stddef.h>

/// 版本号，确认 C 模块已链接
int sou_ccore_version(void);

// MARK: 文件索引

/// getattrlistbulk 读出的一条目录项。name 指向调用方给的缓冲区，下次读之前有效。
typedef struct {
    const char *name;
    uint32_t name_len;
    uint8_t type;        // 0 文件 1 目录 2 符号链接 3 其他
    int32_t error;       // 这一条读属性出错时非 0
    int32_t dev;
    int64_t mtime;
    uint64_t size;
    uint32_t bsd_flags;  // st_flags：UF_HIDDEN、SF_DATALESS 等
} sou_dirent;

/// 批量读一个已打开目录的下一批条目。返回条数，0 读完，-1 出错（看 errno）。
int sou_read_dir(int fd, void *buf, size_t buf_size, sou_dirent *out, int out_cap);

/// 字母位图：a-z 0-9 . - _ 空格各占一位，非 ASCII 字节按值散到其余位。
uint64_t sou_bag(const uint8_t *s, size_t n);

/// (parent, 名字) 的哈希（FNV-1a），给 (parent, name) → 下标 的表用。
uint64_t sou_entry_hash(uint32_t parent, const uint8_t *name, size_t len);

/// 在 [begin, end) 条目的小写名字上找 needle 子串。
/// folded：所有小写名字首尾相接、每个后面一个 0；off[i] 是第 i 个名字的起点（off 有 n+1 项）。
/// flags[i] & skip_mask 非 0 跳过；(flags[i] & need_mask) != need_mask 跳过；位图不含 qbag 跳过。
/// 命中写 out_ids / out_tier（3 名字去扩展名相等，2 前缀，1 词首，0 其他子串），返回条数，最多 cap。
size_t sou_find_substr(const uint8_t *folded, const uint32_t *off, const uint64_t *bag, const uint8_t *flags,
                       uint32_t begin, uint32_t end, uint8_t skip_mask, uint8_t need_mask,
                       const uint8_t *needle, size_t nlen, uint64_t qbag,
                       uint32_t *out_ids, uint8_t *out_tier, size_t cap);

/// 同上，但只要求 needle 是名字的子序列（模糊遍的预筛）。返回条数，最多 cap。
size_t sou_find_subseq(const uint8_t *folded, const uint32_t *off, const uint64_t *bag, const uint8_t *flags,
                       uint32_t begin, uint32_t end, uint8_t skip_mask, uint8_t need_mask,
                       const uint8_t *needle, size_t nlen, uint64_t qbag,
                       uint32_t *out_ids, size_t cap);

#endif
