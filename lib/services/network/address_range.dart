/// A run of IPv4 addresses to scan: a network (`192.168.1.0/24`), a span
/// (`10.0.0.5-40`, `10.0.0.5-10.0.0.40`) or one address.
///
/// The shape is fixed by NETWORK_PLAN.md; stream A writes the body.
class AddressRange {
  /// The most addresses one scan may cover.
  static const int maxAddresses = 1024;

  /// Reads what a person typed. Throws a [FormatException], with a message
  /// fit to show under the field, for text that is not a range, a range of
  /// more than [maxAddresses], or anything IPv6.
  factory AddressRange.parse(String text) =>
      throw UnimplementedError('NETWORK_PLAN.md, stream A');

  /// How many addresses a scan of this would probe. A network's own address
  /// and its broadcast address are not counted and not probed.
  int get length => throw UnimplementedError('NETWORK_PLAN.md, stream A');

  /// Every address to probe, in order, as text.
  Iterable<String> get addresses =>
      throw UnimplementedError('NETWORK_PLAN.md, stream A');

  /// Whether every address lies in a range a scan is allowed to cover:
  /// `10/8`, `172.16/12`, `192.168/16`, `169.254/16` or `100.64/10`.
  ///
  /// The engine refuses a range that is not; this is not the screen's rule
  /// to enforce or to waive.
  bool get isPrivate => throw UnimplementedError('NETWORK_PLAN.md, stream A');
}
