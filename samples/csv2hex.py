#!/usr/bin/env python3
"""把合成的餐补来件 CSV 打包成 64 位十六进制字(供 trace_check_tb 使用)。

字格式(与 fixture/trace_rom.v 一致):
  [63:56] 延迟拍数  [55:48] 保留(0)  [47:40] 事件类型
  [39:24] 参数A     [23:8]  参数B    [7:0]   保留(0)

事件类型(本产品验证约定):
  1 额度批次      A=授予份数
  2 刷卡授券      A=券号        B[15:8]=餐点 B[3:0]=限额份数
  3 机器接单      A=券号
  4 部分出餐回执  A=券号        B[3:0]=累计份数 B[8]=final B[9]=售罄
  5 营业日关店    A=餐点(A=255 表示服务端午夜,测试台约定)
  6 断网/恢复     A=餐点        B[0]=1 离线 / 0 恢复
  7 骑手查询      A=券号

CSV 列: record,delay_ticks,type,arg_a,arg_b[,note](note 仅注释,忽略)。
用法: python3 samples/csv2hex.py samples/crossday.csv > samples/crossday.hex
"""
import csv
import sys

WORDS = 64


def main(path):
    words = []
    with open(path, newline="") as f:
        for row in csv.reader(f):
            if not row or not row[0].strip() or row[0].strip().startswith("#"):
                continue
            if row[0].strip() == "record":
                continue
            _, delay, typ, arg_a, arg_b = (int(x.strip(), 0) for x in row[:5])
            assert 0 <= delay <= 0xFF, row
            assert 0 <= typ <= 0xFF, row
            assert 0 <= arg_a <= 0xFFFF, row
            assert 0 <= arg_b <= 0xFFFF, row
            words.append((delay << 56) | (typ << 40) | (arg_a << 24) | (arg_b << 8))
    assert len(words) <= WORDS, "trace too long"
    for w in words:
        print("%016x" % w)
    for _ in range(WORDS - len(words)):
        print("0" * 16)


if __name__ == "__main__":
    main(sys.argv[1])
