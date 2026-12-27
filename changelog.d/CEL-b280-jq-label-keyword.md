### Fixed
- The risk checkpoint's label record and one workspace listing read a field named `label` by a bare shorthand; `label` is a jq keyword, and older jq versions refuse the program, so the labels of a card were not filed and its fill-in stopped. Each now names the field (`label: .label`).
