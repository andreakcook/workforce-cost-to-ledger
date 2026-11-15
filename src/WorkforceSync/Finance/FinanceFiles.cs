using System.Text;

namespace WorkforceSync.Finance;

/// <summary>
/// Where finance's on-premises exports live: the ledger, the cost center map and the position budget.
/// In a client build Folder points at their file share (for example \\finance01\exports\payroll);
/// moving from sample data to theirs is this one setting.
/// </summary>
internal sealed class FinanceOptions
{
    public const string Section = "Finance";

    public string Folder { get; set; } = "data/finance";

    public string LedgerFile { get; set; } = "gl_labor.csv";

    public string CostCenterFile { get; set; } = "cost_centers.csv";

    public string PositionBudgetFile { get; set; } = "position_budget.csv";
}

/// <summary>A CSV file read into rows keyed by header name. Values stay text; SQL judges them.</summary>
internal sealed record CsvTable(string Name, IReadOnlyList<string> Headers, IReadOnlyList<IReadOnlyDictionary<string, string>> Rows)
{
    /// <summary>Fails early and clearly when finance changes a column name, instead of loading NULLs.</summary>
    public CsvTable RequireColumns(params string[] columns)
    {
        var missing = columns.Where(c => !Headers.Contains(c, StringComparer.OrdinalIgnoreCase)).ToList();
        if (missing.Count > 0)
        {
            throw new InvalidDataException($"{Name} is missing column(s): {string.Join(", ", missing)}. Found: {string.Join(", ", Headers)}.");
        }
        return this;
    }
}

internal static class CsvReader
{
    public static async Task<CsvTable> ReadFileAsync(string path, CancellationToken cancellationToken)
    {
        if (!File.Exists(path))
        {
            throw new FileNotFoundException($"Finance export not found: {path}", path);
        }
        var text = await File.ReadAllTextAsync(path, Encoding.UTF8, cancellationToken).ConfigureAwait(false);
        return Parse(Path.GetFileName(path), text);
    }

    /// <summary>RFC 4180: quoted fields may hold commas, line breaks and doubled quotes. CRLF or LF line endings.</summary>
    public static CsvTable Parse(string name, string text)
    {
        var records = new List<List<string>>();
        var record = new List<string>();
        var field = new StringBuilder();
        var inQuotes = false;
        var fieldStarted = false;

        for (var i = 0; i < text.Length; i++)
        {
            var c = text[i];
            if (inQuotes)
            {
                if (c == '"' && i + 1 < text.Length && text[i + 1] == '"')
                {
                    field.Append('"');
                    i++;
                }
                else if (c == '"')
                {
                    inQuotes = false;
                }
                else
                {
                    field.Append(c);
                }
                continue;
            }
            switch (c)
            {
                case '"' when field.Length == 0:
                    inQuotes = true;
                    fieldStarted = true;
                    break;
                case ',':
                    record.Add(field.ToString());
                    field.Clear();
                    fieldStarted = true;
                    break;
                case '\r':
                    break;
                case '\n':
                    EndRecord();
                    break;
                default:
                    field.Append(c);
                    fieldStarted = true;
                    break;
            }
        }
        if (inQuotes)
        {
            throw new InvalidDataException($"{name}: a quoted field is never closed.");
        }
        EndRecord();

        if (records.Count == 0)
        {
            throw new InvalidDataException($"{name} is empty; expected a header row.");
        }
        var headers = records[0].Select(h => h.Trim()).ToList();
        var rows = new List<IReadOnlyDictionary<string, string>>(records.Count - 1);
        foreach (var (values, index) in records.Skip(1).Select((r, i) => (r, i + 2)))
        {
            if (values.Count != headers.Count)
            {
                throw new InvalidDataException($"{name} line {index}: {values.Count} fields, header has {headers.Count}.");
            }
            rows.Add(headers.Zip(values).ToDictionary(p => p.First, p => p.Second, StringComparer.OrdinalIgnoreCase));
        }
        return new CsvTable(name, headers, rows);

        void EndRecord()
        {
            if (fieldStarted || field.Length > 0 || record.Count > 0)
            {
                record.Add(field.ToString());
                records.Add(record);
            }
            record = [];
            field.Clear();
            fieldStarted = false;
        }
    }
}
