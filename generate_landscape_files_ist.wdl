version 1.0

task generate_landscape_files {

  input {
    String sample
    String data_dir
    String bucket_path_landscape_files
    Int tile_size
    String celldega_docker_image
    String image_tile_layer
    # "Xenium", "MERSCOPE" or "Atera". Atera bundles are detected by celldega
    # itself (experiment.spatial); here it only enables the input check below.
    String technology = "Xenium"
    Int disk_gb = 200
    # Re-run only the Clustergram marker store (markers.zarr) for a sample whose other
    # landscape files already exist under bucket_path_landscape_files/sample: skips the
    # raw-data download and dega.pre.main, reads cbg/, df_sig.parquet and cell_clusters/
    # back from the bucket, and uploads just markers.zarr.
    Boolean markers_only = false
  }

  command <<<
    #!/bin/bash
    set -euo pipefail
    IFS=$'\n\t'

    SAMPLE="~{sample}"
    USER_DATA_DIR="~{data_dir}"
    USER_OUTPUT_DIR="~{bucket_path_landscape_files}"
    MARKERS_ONLY="~{markers_only}"

    DATA_ROOT="${PWD}"
    OUTDIR="${DATA_ROOT}/landscape_files_temp"
    IN_DIR="${DATA_ROOT}/${SAMPLE}"

    mkdir -p "${IN_DIR}" "${OUTDIR}"

    # Atera bundles also hold large files celldega never reads (3D morphology,
    # binned transcripts, the CSC matrix, diffexp output); skip them to save
    # download time and local disk.
    AWS_EXTRA_EXCLUDES=()
    GCS_EXTRA_EXCLUDES=()
    if [[ "~{technology}" == "Atera" ]]; then
      AWS_EXTRA_EXCLUDES=(--exclude "morphology_3d/*" --exclude "diffexp_genes/*" --exclude "binned_transcripts.zarr.zip" --exclude "csc_cell_feature_matrix.zarr.zip")
      GCS_EXTRA_EXCLUDES=(--exclude "^(morphology_3d/|diffexp_genes/|binned_transcripts\.zarr\.zip$|csc_cell_feature_matrix\.zarr\.zip$)")
    fi

    if [[ "${MARKERS_ONLY}" != "true" ]]; then
    echo "Checking data_dir source: ${USER_DATA_DIR}"

    if [[ "${USER_DATA_DIR}" == s3://* ]]; then
      echo "Detected AWS S3 path, using aws s3 sync..."
      aws s3 sync "${USER_DATA_DIR%/}/${SAMPLE}" "${IN_DIR}/" --exclude "._*" --exclude ".DS_Store" ${AWS_EXTRA_EXCLUDES[@]+"${AWS_EXTRA_EXCLUDES[@]}"}

    elif [[ "${USER_DATA_DIR}" == gs://* ]]; then
      echo "Detected Google Cloud Storage path, using gcloud storage rsync..."
      gcloud storage rsync -r ${GCS_EXTRA_EXCLUDES[@]+"${GCS_EXTRA_EXCLUDES[@]}"} "${USER_DATA_DIR%/}/${SAMPLE}" "${IN_DIR}/"

    else
      echo "ERROR: data_dir must start with s3:// or gs://"
      exit 1
    fi

    if [[ -z "$(find "${IN_DIR}" -type f -print -quit)" ]]; then
      echo "ERROR: No files found under ${USER_DATA_DIR}/${SAMPLE}." >&2
      exit 2
    fi

    # A 10x Atera bundle is what celldega's Xenium pipeline reads through its
    # Atera readers; fail early (before the long run) if the bundle is incomplete.
    if [[ "~{technology}" == "Atera" ]]; then
      echo "Checking Atera bundle in ${IN_DIR}..."
      ATERA_MISSING=()
      for f in experiment.spatial cells.zarr.zip transcripts.zarr.zip cell_feature_matrix.zarr.zip; do
        [[ -e "${IN_DIR}/${f}" ]] || ATERA_MISSING+=("${f}")
      done
      # celldega reads morphology_2d/ch*.ome.tif (ch0000 = DAPI)
      if [[ -z "$(find "${IN_DIR}/morphology_2d" -maxdepth 1 -name 'ch*.ome.tif' -print -quit 2>/dev/null)" ]]; then
        ATERA_MISSING+=("morphology_2d/ch*.ome.tif")
      fi
      if [[ "${#ATERA_MISSING[@]}" -gt 0 ]]; then
        echo "ERROR: Atera bundle ${USER_DATA_DIR%/}/${SAMPLE} is missing: ${ATERA_MISSING[*]}" >&2
        exit 2
      fi
    fi

    export SAMPLE DATA_ROOT OUTDIR

    echo "Running celldega $(python3 -c 'import celldega; print(celldega.__version__)') (image: ~{celldega_docker_image})"
    python3 <<'PY'
import os
import celldega as dega

# Atera bundles store the last chunk of some string arrays (e.g. obs/barcode in
# cell_feature_matrix.zarr.zip) without padding it to the declared chunk size, which
# zarr 3 refuses to read ("cannot reshape array of size 575154 into shape (1000000,)").
# Retry just those chunks with padding; everything else is read as before.
def patch_zarr_short_object_chunks():
    """Let zarr 3 read zarr v2 string chunks that are shorter than the declared chunk shape.

    The Atera bundles store the last chunk of some string arrays (e.g. obs/barcode) with only the
    real values, not padded to the chunk size (575154 values for a 1,000,000 chunk), and zarr 3
    refuses to reshape them. Retry such a chunk with padding. Chunks that already decode fine,
    and non-string arrays, are untouched.
    """
    import numpy as np
    from numcodecs.compat import ensure_ndarray_like
    from zarr.codecs import _v2
    from zarr.registry import get_ndbuffer_class

    cls = _v2.V2Codec
    if getattr(cls, "_short_chunk_patch", False):
        return

    def decode_padded(codec, chunk_bytes, chunk_spec):
        data = chunk_bytes.as_array_like()
        chunk = codec.compressor.decode(data) if codec.compressor else data
        for f in reversed(codec.filters or ()):
            chunk = f.decode(chunk)
        chunk = ensure_ndarray_like(chunk)
        if chunk.dtype != object:
            raise ValueError("cannot reshape short non-string chunk")
        chunk = chunk.reshape(-1, order="A")
        expected = int(np.prod(chunk_spec.shape))
        if chunk.size > expected:
            raise ValueError(f"cannot reshape array of size {chunk.size} into shape {chunk_spec.shape}")
        fill = getattr(chunk_spec, "fill_value", None)
        padded = np.full(expected, "" if fill is None else fill, dtype=object)
        padded[: chunk.size] = chunk
        padded = padded.reshape(chunk_spec.shape, order=chunk_spec.order)
        return get_ndbuffer_class().from_ndarray_like(padded)

    original_single = cls._decode_single

    async def _decode_single(self, chunk_bytes, chunk_spec):
        try:
            return await original_single(self, chunk_bytes, chunk_spec)
        except ValueError as exc:
            if "cannot reshape" not in str(exc):
                raise
            return decode_padded(self, chunk_bytes, chunk_spec)

    cls._decode_single = _decode_single

    original_sync = getattr(cls, "_decode_sync", None)
    if original_sync is not None:   # newer zarr 3 versions decode through a sync method

        def _decode_sync(self, chunk_bytes, chunk_spec):
            try:
                return original_sync(self, chunk_bytes, chunk_spec)
            except ValueError as exc:
                if "cannot reshape" not in str(exc):
                    raise
                return decode_padded(self, chunk_bytes, chunk_spec)

        cls._decode_sync = _decode_sync

    cls._short_chunk_patch = True

def verify_atera_barcodes(bundle):
    """Check that the patched zarr read of obs/barcode returns exactly the stored values.

    Reads the barcodes twice -- through zarr (with the patch) and straight from the zip with
    numcodecs -- and requires identical values, the declared length, no empty strings, and that
    every barcode is a cell in cells.zarr.zip. Raises (failing the job in seconds) otherwise.
    """
    import json
    import zipfile
    from pathlib import Path

    import numcodecs
    import numpy as np
    import zarr

    bundle = Path(bundle)
    cbg_path = bundle / "cell_feature_matrix.zarr.zip"

    # 1) the patched zarr read
    root = zarr.open_group(store=zarr.storage.ZipStore(str(cbg_path), mode="r"), mode="r")
    via_zarr = np.asarray(root["obs"]["barcode"][:], dtype=object).astype(str)
    n_rows = int(tuple(root["X"].attrs["shape"])[0])

    # 2) an independent read: decode the raw stored chunks with numcodecs, bypassing zarr
    with zipfile.ZipFile(cbg_path) as zf:
        meta_name = next(n for n in zf.namelist() if n.endswith("obs/barcode/.zarray"))
        prefix = meta_name[: -len(".zarray")]
        meta = json.loads(zf.read(meta_name))
        if meta["dtype"] != "|O":
            raise RuntimeError(f"obs/barcode has dtype {meta['dtype']}, not a string-object array; cannot verify")
        length, chunk_len = meta["shape"][0], meta["chunks"][0]
        compressor = numcodecs.get_codec(meta["compressor"]) if meta.get("compressor") else None
        filters = [numcodecs.get_codec(f) for f in (meta.get("filters") or [])]
        parts = []
        n_chunks = -(-length // chunk_len)
        for i in range(n_chunks):
            data = zf.read(f"{prefix}{i}")
            if compressor is not None:
                data = compressor.decode(data)
            for f in reversed(filters):
                data = f.decode(data)
            values = np.asarray(data, dtype=object).reshape(-1)
            expected = min(chunk_len, length - i * chunk_len)    # real values in this chunk
            if len(values) < expected or (i < n_chunks - 1 and len(values) != chunk_len):
                raise RuntimeError(f"obs/barcode chunk {i} holds {len(values)} values, expected {expected}")
            parts.append(values[:expected])
        independent = np.concatenate(parts).astype(str)

    problems = []
    if len(via_zarr) != length:
        problems.append(f"zarr read returned {len(via_zarr)} barcodes, the array declares {length}")
    if length != n_rows:
        problems.append(f"{length} barcodes but the matrix has {n_rows} rows")
    if not np.array_equal(via_zarr, independent):
        problems.append("the patched zarr read differs from the independent numcodecs read")
    if (via_zarr == "").any():
        problems.append("empty barcodes in the result (padding leaked)")

    # 3) cross-check against a second array that never needed the patch: the cell ids in cells.zarr.zip
    try:
        from celldega.pre.atera import _encode_cell_ids
    except ImportError:
        _encode_cell_ids = None
        print("note: could not import celldega's cell-id encoder; skipping the cells.zarr.zip cross-check")
    if _encode_cell_ids is not None:
        cells = zarr.open_group(store=zarr.storage.ZipStore(str(bundle / "cells.zarr.zip"), mode="r"), mode="r")
        cell_ids = _encode_cell_ids(cells["cell_id"][:])
        in_cells = np.isin(via_zarr, cell_ids)
        if not in_cells.all():
            problems.append(f"{int((~in_cells).sum())} barcodes are not cell ids in cells.zarr.zip")
        print(f"verify: {len(via_zarr):,} barcodes; {int(in_cells.sum()):,} found in cells.zarr.zip ({len(cell_ids):,} cells)")

    if problems:
        raise RuntimeError("Atera barcode check FAILED: " + "; ".join(problems))
    print(f"verify: OK -- patched zarr read == independent read for all {len(via_zarr):,} barcodes "
          f"(chunk size {chunk_len:,}, {n_chunks} chunk(s))")


def patch_atera_cluster_signatures():
    """Compute the Atera cluster signatures (df_sig) one gene at a time.

    celldega's atera_cluster_signatures converts the whole sparse cells x genes table into one scipy
    matrix (DataFrame.sparse.to_coo), which needs int64 row/column/value arrays for every nonzero plus
    concatenated copies -- hundreds of GB for millions of cells, so the container is OOM-killed (137).
    This gives the same result (mean expression per cluster) with a bincount per gene column.
    """
    import numpy as np
    import pandas as pd
    import celldega.pre as pre
    import celldega.pre.atera as atera

    def atera_cluster_signatures(cbg, clusters):
        clusters = clusters.reindex(cbg.index)
        valid = clusters.notna().to_numpy()
        cluster_names = sorted(clusters[valid].unique().tolist())
        n_clusters = len(cluster_names)
        codes = np.full(len(cbg.index), -1, dtype=np.int64)
        codes[valid] = pd.Categorical(clusters[valid], categories=cluster_names).codes
        counts = np.bincount(codes[valid], minlength=n_clusters).astype(float)
        sums = np.zeros((cbg.shape[1], n_clusters))
        for j, (_, col) in enumerate(cbg.items()):
            arr = col.array                      # pandas SparseArray: only the nonzero cells
            c = codes[np.asarray(arr.sp_index.indices)]
            keep = c >= 0
            sums[j] = np.bincount(c[keep], weights=np.asarray(arr.sp_values, dtype=float)[keep], minlength=n_clusters)
        return pd.DataFrame(sums / counts, index=cbg.columns.tolist(), columns=cluster_names)

    atera.atera_cluster_signatures = atera_cluster_signatures
    pre.atera_cluster_signatures = atera_cluster_signatures   # celldega.pre imported it by name


if "~{technology}" == "Atera":
    patch_zarr_short_object_chunks()
    print("Applied the zarr short string-chunk patch for Atera")
    patch_atera_cluster_signatures()
    print("Applied the low-memory cluster signature patch for Atera")
    # Fail fast (seconds, before the long run) unless the patched read returns exactly the stored barcodes
    verify_atera_barcodes(os.path.join(os.environ["DATA_ROOT"], os.environ["SAMPLE"]))

dega.pre.main(
    sample=os.environ["SAMPLE"],
    data_root_dir=os.environ["DATA_ROOT"],
    tile_size=~{tile_size},
    image_tile_layer="~{image_tile_layer}",
    path_dega_files=os.environ["OUTDIR"],
    use_int_index=True,
)
PY
    else
      echo "markers_only: reading existing landscape files from ${USER_OUTPUT_DIR%/}/${SAMPLE}/"
      if [[ "${USER_OUTPUT_DIR}" == s3://* ]]; then
        aws s3 sync "${USER_OUTPUT_DIR%/}/${SAMPLE}/" "${OUTDIR}/" --exclude "*" --include "cbg/*" --include "df_sig.parquet" --include "cell_clusters/*" --no-progress
      elif [[ "${USER_OUTPUT_DIR}" == gs://* ]]; then
        gcloud storage cp -r "${USER_OUTPUT_DIR%/}/${SAMPLE}/cbg" "${USER_OUTPUT_DIR%/}/${SAMPLE}/cell_clusters" "${USER_OUTPUT_DIR%/}/${SAMPLE}/df_sig.parquet" "${OUTDIR}/"
      else
        echo "ERROR: bucket_path_landscape_files must start with s3:// or gs://"
        exit 1
      fi
      for f in df_sig.parquet cell_clusters/cluster.parquet cell_clusters/meta_cluster.parquet; do
        [[ -e "${OUTDIR}/${f}" ]] || { echo "ERROR: ${f} not found under ${USER_OUTPUT_DIR%/}/${SAMPLE}/ (markers_only needs a finished run)" >&2; exit 2; }
      done
      if [[ -z "$(find "${OUTDIR}/cbg" -name '*.parquet' -print -quit 2>/dev/null)" ]]; then
        echo "ERROR: no cbg/*.parquet under ${USER_OUTPUT_DIR%/}/${SAMPLE}/" >&2
        exit 2
      fi
      export SAMPLE DATA_ROOT OUTDIR
    fi

    # Precompute the Clustergram marker store (markers.zarr) so the visualization
    # notebook only has to read it from disk. Runs in its own python process and
    # a failure here does not skip the sync below, so the (slow) landscape files
    # are never lost; the task is still failed at the end.
    ZARR_STATUS=0
    python3 <<'PY' || ZARR_STATUS=$?
import os
import shutil
from concurrent.futures import ThreadPoolExecutor
from importlib.metadata import version as _pkg_version
from pathlib import Path

import anndata as ad
import celldega as dega
import numpy as np
import pandas as pd
from scipy import stats
from statsmodels.stats.multitest import multipletests

assert int(_pkg_version("zarr").split(".")[0]) >= 3, "zarr >= 3 is required"

MARKER_LEVELS = [1, 2, 3, 5, 10, 25, 50, 75]   # top markers per Leiden cluster, one precomputed Clustergram view each
N_THREADS = min(32, os.cpu_count() or 1)       # parallel reads of cbg/<gene>.parquet

region_dir = Path(os.environ["OUTDIR"])
out_path = region_dir / "markers.zarr"

meta_cluster = pd.read_parquet(region_dir / "cell_clusters" / "meta_cluster.parquet")
df_sig = pd.read_parquet(region_dir / "df_sig.parquet")
cell_cluster = pd.read_parquet(region_dir / "cell_clusters" / "cluster.parquet")["cluster"].astype(str)
def _cluster_key(label):
    # numeric labels sort numerically (2 before 10); anything else sorts by name
    s = str(label)
    return (0, int(s), s) if s.lstrip("-").isdigit() else (1, 0, s)

clusters = sorted(df_sig.columns, key=_cluster_key)   # Leiden cluster labels
genes = df_sig.index.tolist()

# Cell x gene counts from the per-gene cbg files (sparse: cell position -> count).
# The full cells x genes matrix is never built: scanpy's marker ranking copies it for every
# cluster and ran out of memory on millions of cells, so the statistics below are accumulated
# gene by gene instead (same numbers as normalize_total + log1p + rank_genes_groups "t-test").
def load_gene(gene):
    path = region_dir / "cbg" / f"{gene}.parquet"
    if not path.exists():          # celldega writes no file for a gene without any counts in this region
        return np.empty(0, dtype=np.int32), np.empty(0, dtype="float32")
    counts = pd.read_parquet(path).iloc[:, 0]
    return counts.index.to_numpy().astype(np.int32), counts.to_numpy(dtype="float32")

with ThreadPoolExecutor(N_THREADS) as pool:
    per_gene = list(pool.map(load_gene, genes))
print(f"{sum(len(rows) == 0 for rows, _ in per_gene):,} genes have no counts in this region (no cbg file)")

n_cells, n_genes, n_clusters = len(cell_cluster), len(genes), len(clusters)
codes = pd.Categorical(cell_cluster.values, categories=clusters).codes.astype(np.int64)
n_unclustered = int((codes < 0).sum())
codes[codes < 0] = n_clusters      # cells without a cluster only count as "rest", as in scanpy
group_n = np.bincount(codes, minlength=n_clusters + 1).astype(np.float64)
print(f"{n_cells:,} cells x {n_genes:,} genes; {n_unclustered:,} cells without a cluster are ignored")

# normalize_total: scale every cell to the median total count of the non-empty cells
totals = np.zeros(n_cells)
for rows, vals in per_gene:
    totals[rows] += vals           # cell positions are unique within a gene
scale = np.zeros(n_cells)
np.divide(np.median(totals[totals > 0]), totals, out=scale, where=totals > 0)
del totals

# log1p, then per cluster: sum, sum of squares and number of cells with expression > 0
sums = np.zeros((n_clusters + 1, n_genes))
squares = np.zeros((n_clusters + 1, n_genes))
detected = np.zeros((n_clusters + 1, n_genes))
for j in range(n_genes):
    rows, vals = per_gene[j]
    per_gene[j] = None             # release as we go
    x = np.log1p(vals * scale[rows])
    c = codes[rows]
    sums[:, j] = np.bincount(c, weights=x, minlength=n_clusters + 1)
    squares[:, j] = np.bincount(c, weights=x * x, minlength=n_clusters + 1)
    detected[:, j] = np.bincount(c, weights=(vals > 0), minlength=n_clusters + 1)
del per_gene, scale, codes

def mean_var(total, total_sq, n):
    mean = total / n
    var = np.maximum(total_sq / n - mean**2, 0.0)
    if n > 1:
        var *= n / (n - 1)         # unbiased variance, as scanpy
    return mean, var

# Marker ranking: each cluster vs the rest, Welch's t-test with Benjamini-Hochberg correction
total_sum, total_sq = sums.sum(axis=0), squares.sum(axis=0)
frames = []
for g, cluster in enumerate(clusters):
    n1, n2 = group_n[g], n_cells - group_n[g]
    if n1 == 0 or n2 == 0:
        continue
    mean1, var1 = mean_var(sums[g], squares[g], n1)
    mean2, var2 = mean_var(total_sum - sums[g], total_sq - squares[g], n2)
    with np.errstate(invalid="ignore", divide="ignore"):
        scores, pvals = stats.ttest_ind_from_stats(mean1, np.sqrt(var1), n1, mean2, np.sqrt(var2), n2, equal_var=False)
    scores = np.where(np.isnan(scores), 0.0, scores)
    pvals = np.where(np.isnan(pvals), 1.0, pvals)
    pvals_adj = multipletests(pvals, alpha=0.05, method="fdr_bh")[1]
    logfoldchanges = np.log2((np.expm1(mean1) + 1e-9) / (np.expm1(mean2) + 1e-9))
    order = np.argsort(-scores, kind="stable")
    frames.append(pd.DataFrame({
        "group": cluster,
        "names": np.asarray(genes, dtype=object)[order],
        "scores": scores[order],
        "logfoldchanges": logfoldchanges[order],
        "pvals": pvals[order],
        "pvals_adj": pvals_adj[order],
        "rank": np.arange(n_genes),
    }))
assert frames, "need at least one cluster with cells inside and outside it to rank markers"
markers = pd.concat(frames, ignore_index=True)

# Color each gene by the cluster where its marker score is highest
best_group = markers.sort_values("scores", ascending=False).drop_duplicates("names").set_index("names")["group"]
var = pd.DataFrame(index=pd.Index(genes))
var["leiden_marker"] = pd.Categorical(best_group.reindex(var.index), categories=clusters)

# Cluster signatures (mean log-normalized expression, the color) and the fraction of cells
# expressing each gene (dot size), laid out as dega.clust.Matrix(adata, groupby="leiden") would
present = group_n[:n_clusters] > 0
group_names = [name for name, keep in zip(clusters, present) if keep]
group_sizes = group_n[:n_clusters][present]
palette = dict(zip(clusters, meta_cluster.loc[clusters, "color"].tolist()))   # same colors as the Landscape
obs = pd.DataFrame({"leiden": group_names, "n_cells": group_sizes.astype(int)}, index=pd.Index(group_names))
obs["color"] = [palette.get(name, "#808080") for name in group_names]
signature = ad.AnnData(X=(sums[:n_clusters][present] / group_sizes[:, None]).astype(np.float32), obs=obs, var=var.copy())
signature.uns["leiden_colors"] = obs["color"].tolist()
signature.uns["rank_genes_groups"] = {column: markers[column].tolist() for column in markers.columns}
signature.uns["axis_entities"] = {
    "row_entity": {"entity": "gene", "attr": "name"},
    "col_entity": {"entity": "cell", "attr": "leiden"},
}
fraction = ad.AnnData(
    X=detected[:n_clusters][present] / group_sizes[:, None],
    obs=pd.DataFrame(index=pd.Index(group_names)),
    var=var.copy(),
)
del sums, squares, detected, markers

mat = dega.clust.Matrix(signature, col_attr=["leiden"], row_attr=["leiden_marker"])
mat.set_size_matrix(fraction)
mat.norm("row", by="zscore")
mat.cluster(view="rank_genes_groups", levels=MARKER_LEVELS)

if out_path.exists():
    shutil.rmtree(out_path)
mat.write_zarr(out_path)

for view in mat.views:
    print(f"  {view['level']:>3} markers/cluster -> {view['n_rows']} genes")
print(f"wrote {out_path}")

# Check that the store opens
dega.clust.Matrix.read_zarr(out_path)
PY

    echo "Syncing outputs back to bucket..."

    if [[ "${MARKERS_ONLY}" == "true" ]]; then
      # only markers.zarr is new; replace the stored copy rather than merge into it
      if [[ -d "${OUTDIR}/markers.zarr" ]]; then
        if [[ "${USER_OUTPUT_DIR}" == s3://* ]]; then
          aws s3 sync "${OUTDIR}/markers.zarr/" "${USER_OUTPUT_DIR%/}/${SAMPLE}/markers.zarr/" --delete --no-progress
        else
          gcloud storage rsync -r --delete-unmatched-destination-objects "${OUTDIR}/markers.zarr" "${USER_OUTPUT_DIR%/}/${SAMPLE}/markers.zarr"
        fi
      fi
    elif [[ "${USER_OUTPUT_DIR}" == s3://* ]]; then
      aws s3 sync "${OUTDIR}/" "${USER_OUTPUT_DIR%/}/${SAMPLE}/" --no-progress
    elif [[ "${USER_OUTPUT_DIR}" == gs://* ]]; then
      gcloud storage rsync -r "${OUTDIR}/" "${USER_OUTPUT_DIR%/}/${SAMPLE}/"
    else
      echo "ERROR: bucket_path_landscape_files must start with s3:// or gs://"
      exit 1
    fi

    if [[ "${ZARR_STATUS}" -ne 0 ]]; then
      echo "ERROR: markers.zarr generation failed (exit ${ZARR_STATUS}); the other landscape files were synced." >&2
      exit "${ZARR_STATUS}"
    fi

    echo "Done."
  >>>

  runtime {
    docker: celldega_docker_image
    memory: "200 GB"
    disks: "local-disk ~{disk_gb} HDD"
    preemptible: 0
  }
}
