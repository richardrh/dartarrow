import 'dart:io';

import 'package:dartarrow/arrow.dart' as pa;
import 'package:dartarrow/compute.dart' as pc;
import 'package:dartarrow/dataset.dart' as ds;

void main() {
  final directory = Directory.systemTemp.createTempSync('sales');
  final sales = pa.table({
    'year': [2023, 2024, 2024, 2023],
    'city': ['Oslo', 'Rome', 'Oslo', 'Rome'],
    'price': [1.5, 2.5, 3.5, 4.5],
    'count': [2, 4, 1, 3],
  });
  ds.writeDataset(
    sales,
    directory,
    format: 'parquet',
    partitioning: ['year'],
    partitioningFlavor: 'hive',
  ); // year=2023/part-0.parquet, year=2024/part-0.parquet

  final data = ds.dataset(directory, partitioning: 'hive');
  final found = data.toTable(
    columns: {
      'city': pc.field('city'),
      'total': pc.field('price') * pc.field('count'),
    },
    filter: pc.field('year') >= 2024, // only opens year=2024
  );
  found.toDartList().forEach(print);
  // {city: Rome, total: 10.0}
  // {city: Oslo, total: 3.5}
  directory.deleteSync(recursive: true);
}
