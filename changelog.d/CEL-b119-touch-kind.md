### Fixed
- A pay-per-use service found in a file is listed under "It touches" as money, on that file's own line, even when a money path of another file is listed. It used to be dropped, and the model's own settings touch for the same file stood in its place.
- Each path under "It touches" is one line, of the kind of its strongest signal, with every signal that tripped on it. A model touch that names a path the check tripped on, or says only a path, is no longer listed.
- The explanation model is asked to say what changes in each touch. Cards already made show these rules at their next run, with no new model call.
- A touch that names a setting key, such as "app.json expo.name", is kept: only a folder or a known file extension (build.gradle, config.plist and main.tf included) counts as a path. A signal the diff shows only in a test or fixture file is not listed as a touch, and a sentence about a fake or a fixture is kept.
