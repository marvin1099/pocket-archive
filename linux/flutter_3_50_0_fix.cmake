# Flutter 3.50.0's Linux engine draws each frame half a window down and to the
# left when it composites without glBlitFramebuffer. See
# https://github.com/flutter/flutter/issues/195885; the engine fix is in
# https://github.com/flutter/flutter/pull/196083.
#
# Flutter 3.50.0 blocklists NVIDIA for glBlitFramebuffer. On the affected
# proprietary drivers, this sends every frame through the broken fallback.
# This changes only the bundled copy of an exactly identified 3.50.0 engine,
# renaming that blocklist entry so the engine uses the driver's blit path. The
# SDK copy is untouched, and other Flutter engine versions are left alone.
# Remove this workaround after upgrading to a Flutter SDK with the upstream fix
# and verifying Linux rendering on NVIDIA at fractional display scaling.
function(fix_flutter_3_50_0_engine library)
  file(SHA256 "${library}" hash)

  # Flutter 3.50.0 debug, profile, and release engine library hashes.
  set(broken
    f38c8d6a0ef588b58daccdecaf2000f5cbdad267979369560c347a40af3eb258
    c31a78ca3aec4413815cb277b60ab4c1d42d4f00dd15bb3c1c21496f718e9786
    cb40d5867033badfa1a38072fab83f1c60ec1520c303a4810f49979f0ba5df04)

  # Expected hashes after changing the blocklist string.
  set(fixed
    0670e5e867807b2d07cffb30efacc23b2eb0c7e9b9abbf3334eebf6d10e6682e
    a11eeafeb542e1a2853b9c9a64708cf61a28466bcb0134c83e7260b61dccc267
    9d44e31942d73bcc26b1df6e1bd75235552792d58f0559e795c0608b13eb8c02)

  list(FIND broken "${hash}" index)
  if(index EQUAL -1)
    return()
  endif()

  list(GET fixed ${index} expected)

  # Replace the only NUL-delimited NVIDIA blocklist entry. Both strings have
  # equal length, so no other bytes or offsets in the shared library change.
  execute_process(
    COMMAND "${CMAKE_COMMAND}" -E env LC_ALL=C sed -i
      "s/\\x00NVIDIA\\x00/\\x00NOBLKL\\x00/"
      "${library}"
    RESULT_VARIABLE result)

  file(SHA256 "${library}" hash)
  if(NOT result EQUAL 0 OR NOT hash STREQUAL expected)
    message(FATAL_ERROR
      "Could not apply the Flutter 3.50.0 Linux rendering workaround to ${library}")
  endif()

  message(STATUS "Applied Flutter 3.50.0 NVIDIA rendering workaround: ${library}")
endfunction()
