# Idempotent Apple Silicon optimizations for OpenSfM:
# 1) Use Apple's Accelerate Sparse solver (AMX) in Ceres bundle adjustment on macOS.
# 2) Wire ODX's Apple Metal GPU L2 matcher ("METAL" matcher_type) into matching.py
#    with zero fork()-after-Metal hazards and automatic CPU fallback.

# --- 1. bundle_adjuster.cc: Ceres ACCELERATE_SPARSE on macOS ---
if(EXISTS "${OPENSFM_SOURCE_DIR}/opensfm/src/lib/bundle/src/bundle_adjuster.cc")
    set(bundle_cc "${OPENSFM_SOURCE_DIR}/opensfm/src/lib/bundle/src/bundle_adjuster.cc")
else()
    set(bundle_cc "${OPENSFM_SOURCE_DIR}/opensfm/src/bundle/src/bundle_adjuster.cc")
endif()
file(READ "${bundle_cc}" ba_contents)

set(ba_inc_old "#include <stdexcept>")
set(ba_inc_new "#include <cstdlib>\n#include <stdexcept>")
string(FIND "${ba_contents}" "#include <cstdlib>" ba_has_cstdlib)
if(ba_has_cstdlib EQUAL -1)
    string(FIND "${ba_contents}" "${ba_inc_old}" ba_inc_pos)
    if(NOT ba_inc_pos EQUAL -1)
        string(REPLACE "${ba_inc_old}" "${ba_inc_new}" ba_contents "${ba_contents}")
    endif()
endif()

set(ba_solver_old "  options.sparse_linear_algebra_library_type = ceres::SUITE_SPARSE;")
set(ba_solver_new
"#if defined(__APPLE__) && !defined(CERES_NO_ACCELERATE_SPARSE)
  const char *disable_accel = std::getenv(\"ODX_DISABLE_ACCELERATE_SPARSE\");
  if (disable_accel && disable_accel[0] != '\\0' && disable_accel[0] != '0') {
    options.sparse_linear_algebra_library_type = ceres::SUITE_SPARSE;
  } else {
    options.sparse_linear_algebra_library_type = ceres::ACCELERATE_SPARSE;
  }
#else
  options.sparse_linear_algebra_library_type = ceres::SUITE_SPARSE;
#endif")

string(FIND "${ba_contents}" "ODX_DISABLE_ACCELERATE_SPARSE" ba_already_patched)
if(ba_already_patched EQUAL -1)
    string(FIND "${ba_contents}" "${ba_solver_old}" ba_solver_pos)
    if(ba_solver_pos EQUAL -1)
        message(FATAL_ERROR "Could not find SUITE_SPARSE line in ${bundle_cc}")
    endif()
    string(REPLACE "${ba_solver_old}" "${ba_solver_new}" ba_contents "${ba_contents}")
    file(WRITE "${bundle_cc}" "${ba_contents}")
endif()

# --- 2. matching.py: Apple Metal GPU batch L2 matching ---
set(matching_py "${OPENSFM_SOURCE_DIR}/opensfm/matching.py")
file(READ "${matching_py}" m_contents)

string(FIND "${m_contents}" "_odx_metal_match_pairs" m_already_patched)
if(m_already_patched EQUAL -1)
    # Match WebODM/OpenSfM c303f195+ layout (with GPU_HAMMING)
    set(m_batch_old
"    use_gpu = overriden_config[\"matcher_type\"].upper() == \"GPU_HAMMING\"
    if use_gpu and not pyfeatures.gpu_matching_available():
        logger.warning(
            \"GPU matching requested but CUDA is not available. Falling back to CPU FLANN.\"
        )
        overriden_config[\"matcher_type\"] = \"FLANN\"
        use_gpu = False

    if use_gpu:
        num_devices = pyfeatures.gpu_num_devices()
        logger.info(
            \"Computing pair matching on GPU (CUDA, %d device(s))\" % num_devices
        )
        # Descriptor matching runs batched on the GPU; robust matching
        # then runs per-pair on the CPU.
        batch_results = match_pairs_with_binary_projection_batched(
            data, pairs, overriden_config, cameras, exifs
        )
        args = list(match_arguments(
            pairs, data, overriden_config, cameras, exifs, poses, batch_results))
    else:
        # Build per-pair arguments
        args = list(match_arguments(
            pairs, data, overriden_config, cameras, exifs, poses, None))

    logger.info(\"Computing pair matching with %d processes\" % processes)
    matches = context.parallel_map(
        match_unwrap_args, args, processes, jobs_per_process)")

    set(m_batch_new
"    eff_matcher = overriden_config[\"matcher_type\"].upper()
    matches = None
    if eff_matcher == \"METAL\" and poses is None:
        matches = _odx_metal_match_pairs(pairs, data, overriden_config, cameras, exifs, processes)
        if matches is None:
            overriden_config[\"matcher_type\"] = \"FLANN\"

    if matches is None:
        use_gpu = overriden_config[\"matcher_type\"].upper() == \"GPU_HAMMING\"
        if use_gpu and not pyfeatures.gpu_matching_available():
            logger.warning(
                \"GPU matching requested but CUDA is not available. Falling back to CPU FLANN.\"
            )
            overriden_config[\"matcher_type\"] = \"FLANN\"
            use_gpu = False

        if use_gpu:
            num_devices = pyfeatures.gpu_num_devices()
            logger.info(
                \"Computing pair matching on GPU (CUDA, %d device(s))\" % num_devices
            )
            # Descriptor matching runs batched on the GPU; robust matching
            # then runs per-pair on the CPU.
            batch_results = match_pairs_with_binary_projection_batched(
                data, pairs, overriden_config, cameras, exifs
            )
            args = list(match_arguments(
                pairs, data, overriden_config, cameras, exifs, poses, batch_results))
        else:
            # Build per-pair arguments
            args = list(match_arguments(
                pairs, data, overriden_config, cameras, exifs, poses, None))

        logger.info(\"Computing pair matching with %d processes\" % processes)
        matches = context.parallel_map(
            match_unwrap_args, args, processes, jobs_per_process)")

    string(FIND "${m_contents}" "${m_batch_old}" m_batch_pos)
    if(m_batch_pos EQUAL -1)
        message(FATAL_ERROR "Could not find GPU_HAMMING / parallel_map block in ${matching_py}")
    endif()
    string(REPLACE "${m_batch_old}" "${m_batch_new}" m_contents "${m_contents}")

    set(m_impl_old
"    elif matcher_type == \"BRUTEFORCE\":
        if symmetric_matching:
            matches = match_brute_force_symmetric(d1, d2, overriden_config)
        else:
            matches = match_brute_force(d1, d2, overriden_config)
    else:
        raise ValueError(\"Invalid matcher_type: {}\".format(matcher_type))")

    set(m_impl_new
"    elif matcher_type == \"METAL\":
        metal_matches = _odx_metal_match_pair_descriptors(d1, d2, overriden_config, symmetric_matching)
        if metal_matches is not None:
            matches = metal_matches
        elif symmetric_matching:
            matches = match_brute_force_symmetric(d1, d2, overriden_config)
        else:
            matches = match_brute_force(d1, d2, overriden_config)
    elif matcher_type == \"BRUTEFORCE\":
        if symmetric_matching:
            matches = match_brute_force_symmetric(d1, d2, overriden_config)
        else:
            matches = match_brute_force(d1, d2, overriden_config)
    else:
        raise ValueError(\"Invalid matcher_type: {}\".format(matcher_type))")

    string(FIND "${m_contents}" "${m_impl_old}" m_impl_pos)
    if(m_impl_pos EQUAL -1)
        message(FATAL_ERROR "Could not find BRUTEFORCE branch in ${matching_py}")
    endif()
    string(REPLACE "${m_impl_old}" "${m_impl_new}" m_contents "${m_contents}")

    set(m_helper
"

def _odx_load_metal_backend():
    try:
        from modules import metal as odx_metal
    except Exception:
        import os as _os, sys as _sys
        # SuperBuild/install/bin/opensfm/opensfm/matching.py -> ODX root is 5 levels up
        _odx_root = _os.path.abspath(_os.path.join(_os.path.dirname(__file__), \"..\", \"..\", \"..\", \"..\", \"..\"))
        if _odx_root not in _sys.path and _os.path.isdir(_os.path.join(_odx_root, \"modules\")):
            _sys.path.insert(0, _odx_root)
        try:
            from modules import metal as odx_metal
        except Exception:
            return None
    return odx_metal if odx_metal.is_available() else None


def _odx_metal_match_pair_descriptors(d1, d2, config, symmetric):
    odx_metal = _odx_load_metal_backend()
    if odx_metal is None:
        return None
    return odx_metal.match_l2(
        d1, d2,
        lowes_ratio=float(config[\"lowes_ratio\"]),
        symmetric=bool(symmetric),
    )


def _odx_metal_match_pairs(pairs, data, overriden_config, cameras, exifs, processes):
    \"\"\"Run exact L2 descriptor matching on Apple Metal GPU in the main process
    (avoiding fork()-after-Metal), then run RANSAC geometric verification in
    parallel worker threads (OpenCV/C++ releases the GIL).\"\"\"
    from concurrent.futures import ThreadPoolExecutor

    odx_metal = _odx_load_metal_backend()
    if odx_metal is None:
        logger.warning(\"ODX Metal matcher requested but unavailable; falling back to CPU\")
        return None

    symmetric = bool(overriden_config[\"symmetric_matching\"])
    ratio = float(overriden_config[\"lowes_ratio\"])
    seg_in_desc = overriden_config[\"matching_use_segmentation\"]
    use_filters = overriden_config[\"matching_use_filters\"]
    min_match = overriden_config[\"robust_matching_min_match\"]

    logger.info(
        \"Computing pair matching on Apple Metal GPU (%s) + %d RANSAC threads\",
        odx_metal.device_name() or \"Metal\",
        max(1, int(processes)),
    )

    # Phase 1: GPU descriptor matching in main process
    candidates = []
    results = []
    for im1, im2 in pairs:
        camera1 = cameras[exifs[im1][\"camera\"]]
        camera2 = cameras[exifs[im2][\"camera\"]]
        fd1 = feature_loader.instance.load_all_data(
            data, im1, masked=True, segmentation_in_descriptor=seg_in_desc
        )
        fd2 = feature_loader.instance.load_all_data(
            data, im2, masked=True, segmentation_in_descriptor=seg_in_desc
        )
        if (
            fd1 is None or fd2 is None
            or len(fd1.points) < 2 or len(fd2.points) < 2
            or fd1.descriptors is None or fd2.descriptors is None
        ):
            results.append((im1, im2, np.array([])))
            continue

        m = odx_metal.match_l2(fd1.descriptors, fd2.descriptors, lowes_ratio=ratio, symmetric=symmetric)
        if m is None:
            # Binary descriptors (uint8) or unexpected fallback
            m = (
                match_brute_force_symmetric(fd1.descriptors, fd2.descriptors, overriden_config)
                if symmetric
                else match_brute_force(fd1.descriptors, fd2.descriptors, overriden_config)
            )
        if use_filters and m:
            m = apply_adhoc_filters(
                data, list(m), im1, camera1, fd1.points, im2, camera2, fd2.points
            )
        if len(m) < min_match:
            logger.info(\"Matching {} <=> {}: {} NO\".format(im1, im2, len(m)))
            results.append((im1, im2, np.array([])))
            continue
        candidates.append((im1, im2, camera1, camera2, fd1.points, fd2.points, np.array(m, dtype=int)))

    # Phase 2: Parallel RANSAC verification in threads (no fork after Metal init)
    def _verify(item):
        im1, im2, camera1, camera2, p1, p2, m_arr = item
        rmatches = _match_robust_impl(p1, p2, m_arr, camera1, camera2, overriden_config)
        m1 = feature_loader.instance.load_mask(data, im1)
        m2 = feature_loader.instance.load_mask(data, im2)
        if m1 is not None and m2 is not None:
            rmatches = unfilter_matches(rmatches, m1, m2)
        ok = len(rmatches) >= min_match
        logger.info(\"Matching {} <=> {}: {} {}\".format(im1, im2, len(m_arr), \"OK\" if ok else \"NO\"))
        if not ok:
            return (im1, im2, np.array([]))
        return (im1, im2, np.array(rmatches, dtype=int))

    max_workers = max(1, int(processes))
    if max_workers == 1 or len(candidates) <= 1:
        for item in candidates:
            results.append(_verify(item))
    else:
        with ThreadPoolExecutor(max_workers=max_workers) as pool:
            for res in pool.map(_verify, candidates):
                results.append(res)
    return results
")

    string(APPEND m_contents "${m_helper}")
    file(WRITE "${matching_py}" "${m_contents}")
else()
    # Upgrade installs already carrying the first Metal matcher patch.
    string(REPLACE
        "_match_robust_impl(im1, im2, p1, p2, m_arr, camera1, camera2, data, overriden_config)"
        "_match_robust_impl(p1, p2, m_arr, camera1, camera2, overriden_config)"
        m_updated "${m_contents}")
    if(NOT "${m_updated}" STREQUAL "${m_contents}")
        file(WRITE "${matching_py}" "${m_updated}")
    endif()
endif()

# --- 3. features.py: Apple Metal SIFT feature extractor ("SIFT_METAL") ---
set(features_py "${OPENSFM_SOURCE_DIR}/opensfm/features.py")
file(READ "${features_py}" f_contents)

string(FIND "${f_contents}" "extract_features_sift_metal" f_already_patched)
if(f_already_patched EQUAL -1)
    set(f_dispatch_old
"    if feature_type == \"SIFT\":
        points, desc = extract_features_sift(image_gray, config, features_count)")

    set(f_dispatch_new
"    if feature_type == \"SIFT\":
        points, desc = extract_features_sift(image_gray, config, features_count)
    elif feature_type == \"SIFT_METAL\":
        points, desc = extract_features_sift_metal(image_gray, config, features_count)")

    string(FIND "${f_contents}" "${f_dispatch_old}" f_dispatch_pos)
    if(f_dispatch_pos EQUAL -1)
        message(FATAL_ERROR "Could not find SIFT dispatch branch in ${features_py}")
    endif()
    string(REPLACE "${f_dispatch_old}" "${f_dispatch_new}" f_contents "${f_contents}")

    set(f_helper
"

def _odx_load_metal_sift():
    try:
        from modules import metal as odx_metal
    except Exception:
        import os as _os, sys as _sys
        _odx_root = _os.path.abspath(_os.path.join(_os.path.dirname(__file__), \"..\", \"..\", \"..\", \"..\", \"..\"))
        if _odx_root not in _sys.path and _os.path.isdir(_os.path.join(_odx_root, \"modules\")):
            _sys.path.insert(0, _odx_root)
        try:
            from modules import metal as odx_metal
        except Exception:
            return None
    return odx_metal if odx_metal.is_available() else None


def extract_features_sift_metal(
    image: NDArray, config: Dict[str, Any], features_count: int
) -> Tuple[NDArray, NDArray]:
    \"\"\"Extract SIFT features on Apple Silicon Metal GPU, falling back to CPU OpenCV SIFT.\"\"\"
    odx_metal = _odx_load_metal_sift()
    if odx_metal is None:
        logger.warning(\"SIFT_METAL requested but Metal backend unavailable; falling back to CPU SIFT\")
        return extract_features_sift(image, config, features_count)

    res = odx_metal.extract_sift(
        image,
        peak_threshold=float(config[\"sift_peak_threshold\"]),
        edge_threshold=float(config[\"sift_edge_threshold\"]),
        octave_layers=int(config[\"sift_octave_layers\"]),
        sigma=float(config[\"sift_sigma\"]),
        min_features=int(features_count),
        max_features=int(config[\"sift_nfeatures\"]),
        root_sift=bool(config[\"feature_root\"]),
    )
    if res is None:
        logger.warning(\"SIFT_METAL extraction failed; falling back to CPU SIFT\")
        return extract_features_sift(image, config, features_count)

    points, desc = res
    if len(points) == 0:
        return np.zeros((0, 4), dtype=np.float32), np.zeros((0, 128), dtype=np.float32)
    return points, desc
")

    string(APPEND f_contents "${f_helper}")
    file(WRITE "${features_py}" "${f_contents}")
endif()
