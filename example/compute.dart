import 'package:dartarrow/arrow.dart' as pa;
import 'package:dartarrow/compute.dart' as pc;

void main() {
  final orders = pa.table({
    'city': ['Oslo', 'Rome', 'Oslo', 'Rome', 'Oslo'],
    'price': [10.0, 4.0, 7.5, null, 12.5],
    'items': [1, 3, 2, 5, 4],
  });

  final revenue = pc.multiply(orders.column('price'), orders.column('items'));
  final withRevenue = orders.appendColumn('revenue', revenue);
  print(pc.sum(revenue).asDart()); // 87.0

  final large = withRevenue.filter(pc.greater(revenue, 10));
  print(large.numRows); // 3

  final byCity = withRevenue.groupBy('city').aggregate([
    ('revenue', 'sum'),
    ('price', 'mean'),
    ([], 'count_all'),
  ]);
  byCity.toDartList().forEach(print);
  // {city: Oslo, revenue_sum: 75.0, price_mean: 10.0, count_all: 3}
  // {city: Rome, revenue_sum: 12.0, price_mean: 4.0, count_all: 2}
}
