### Fixed
- The local sandbox image's free-space floor now holds after the build: the build goes ahead only when free space less the image's size (`CEL_BOX_IMAGE_BUILD_GB`, 3 GB) stays at or above `CEL_BOX_IMAGE_MIN_FREE_GB`. A floor written with a leading zero (`08`, `010`) is read as the decimal number it says, not as octal.
