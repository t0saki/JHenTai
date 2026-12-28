import 'dart:math' as math;
import 'dart:typed_data';

/// Null if [vector] has no direction: it is zero, or contains something else than finite numbers
Float32List? normalizeVector(Float32List vector) {
  double squares = 0;
  for (final double value in vector) {
    squares += value * value;
  }
  if (!squares.isFinite || squares <= 0) {
    return null;
  }
  final double norm = math.sqrt(squares);
  return Float32List.fromList([for (final double value in vector) value / norm]);
}

/// See [RecCoverModelSpec.int8Scale]
Int8List quantizeVector(Float32List vector, double scale) {
  final Int8List result = Int8List(vector.length);
  for (int i = 0; i < vector.length; i++) {
    result[i] = (vector[i] * scale).round().clamp(-127, 127);
  }
  return result;
}

Float32List dequantizeVector(Int8List vector, double scale) {
  final Float32List result = Float32List(vector.length);
  for (int i = 0; i < vector.length; i++) {
    result[i] = vector[i] / scale;
  }
  return result;
}

double cosineSimilarity(List<double> a, List<double> b) {
  if (a.length != b.length) {
    throw ArgumentError('Vectors of different lengths: ${a.length} and ${b.length}');
  }
  double dot = 0;
  double squaresA = 0;
  double squaresB = 0;
  for (int i = 0; i < a.length; i++) {
    dot += a[i] * b[i];
    squaresA += a[i] * a[i];
    squaresB += b[i] * b[i];
  }
  return dot / math.sqrt(squaresA * squaresB);
}
