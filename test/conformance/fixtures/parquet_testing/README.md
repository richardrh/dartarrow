# Parquet files from other writers

Copied unchanged from
[apache/parquet-testing](https://github.com/apache/parquet-testing) at commit
`dd09f3582a7aa86ad6cc6d8445972c845b7b9698`, under the Apache License 2.0
(`LICENSE.txt`): the files of `data/` up to 16 KB, and those of `bad_data/`
with the prefix `bad_`. Files with the `FILE` and `FINITE_VECTOR` annotations
are left out because PyArrow 26 does not open them.

Their contents are described in that repository's `data/README.md`.
`tool/conformance/oracle_parquet.py` records what PyArrow reads from them.
