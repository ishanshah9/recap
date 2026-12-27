"""Fetches a few portraits with hand-made cutouts, to measure background edges.

From P3M-10K (MIT license, https://github.com/JizhiziLi/P3M); faces in this
split are blurred for privacy. Used only while testing, never stored in the
repository. Usage: fetch-portraits.py <folder> [count]
"""
import io
import pathlib
import sys

import fsspec
import pyarrow.parquet as pq
from PIL import Image

URL = "https://huggingface.co/datasets/nobg/P3M-10K/resolve/main/data/P3M_500_P-00000-of-00001.parquet"

out = pathlib.Path(sys.argv[1])
count = int(sys.argv[2]) if len(sys.argv) > 2 else 8
out.mkdir(parents=True, exist_ok=True)
saved = 0
# Reads only the parts it needs, not the whole 290 MB file.
with fsspec.open(URL, block_size=4 * 1024 * 1024) as f:
    for batch in pq.ParquetFile(f).iter_batches(batch_size=4):
        for row in batch.to_pylist():
            photo = Image.open(io.BytesIO(row["image"]["bytes"])).convert("RGB")
            mask = Image.open(io.BytesIO(row["mask"]["bytes"])).convert("L").resize(photo.size)
            s = min(1, 1080 / min(photo.size))
            size = tuple(int(v * s) // 2 * 2 for v in photo.size)
            photo.resize(size, Image.LANCZOS).save(out / f"{saved:02}.image.jpg", quality=95)
            mask.resize(size, Image.LANCZOS).save(out / f"{saved:02}.mask.png")
            saved += 1
            if saved == count:
                sys.exit(0)
