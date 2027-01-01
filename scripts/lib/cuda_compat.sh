#!/usr/bin/env bash
# cuda_ok <driver_cuda> <image_cuda> <disable_require>
# ok if image CUDA <= driver CUDA; a newer image only with disable_require=true and the same major.
# Versions are "major.minor[.patch]"; a non-numeric minor ("12.x") counts as 0.

cuda_ok() {
  local d_maj d_min i_maj i_min _
  IFS=. read -r d_maj d_min _ <<<"$1"
  IFS=. read -r i_maj i_min _ <<<"$2"
  [[ $d_maj =~ ^[0-9]+$ && $i_maj =~ ^[0-9]+$ ]] || return 1
  [[ $d_min =~ ^[0-9]+$ ]] || d_min=0
  [[ $i_min =~ ^[0-9]+$ ]] || i_min=0
  ((i_maj < d_maj || (i_maj == d_maj && i_min <= d_min))) && return 0
  [[ $3 == true ]] && ((i_maj == d_maj))
}
