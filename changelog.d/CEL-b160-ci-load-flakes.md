### Fixed
- The pipeline test for a step that returns a missing field no longer fails now and then on a busy machine. It read only the second tick's words, but a step that ends before the tick that started it has written its start is taken in by that same tick. The test now reads both ticks, and a new test forces that order.
