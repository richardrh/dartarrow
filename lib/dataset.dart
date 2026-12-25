/// Tables spread over many files, as PyArrow's `pyarrow.dataset`. Import with
/// a prefix:
///
/// ```dart
/// import 'package:dartarrow/compute.dart' as pc;
/// import 'package:dartarrow/dataset.dart' as ds;
///
/// final sales = ds.dataset('sales', partitioning: 'hive');
/// final recent = sales.toTable(
///   columns: ['city', 'price'],
///   filter: pc.field('year') >= 2024,
/// );
/// ds.writeDataset(recent, 'recent', format: 'parquet');
/// ```
///
/// Files, and row groups of Parquet files, that cannot have matching rows are
/// not read. Reading is synchronous, one file after the other in order.
library dartarrow_dataset;

export 'src/core.dart'
    show
        CsvFileFormat,
        Dataset,
        DirectoryPartitioning,
        Expression,
        FeatherFileFormat,
        FileFormat,
        FileFragment,
        FileSystemDataset,
        FileWriteOptions,
        FilenamePartitioning,
        Fragment,
        HivePartitioning,
        InMemoryDataset,
        InMemoryFragment,
        IpcFileFormat,
        JsonFileFormat,
        OrcFileFormat,
        ParquetFileFormat,
        ParquetFileFragment,
        Partitioning,
        PartitioningFactory,
        PartitioningSource,
        RowGroupInfo,
        Scanner,
        TaggedRecordBatch,
        UnionDataset,
        WrittenFile,
        dataset,
        parquetDataset,
        partitioning,
        writeDataset;
