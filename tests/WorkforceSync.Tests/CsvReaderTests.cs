using WorkforceSync.Finance;

namespace WorkforceSync.Tests;

public class CsvReaderTests
{
    [Fact]
    public void Quoted_fields_keep_commas_quotes_and_line_breaks()
    {
        var csv = CsvReader.Parse("t.csv", "id,memo\r\n1,\"Payroll, wages\"\r\n2,\"He said \"\"ok\"\"\"\n3,\"two\nlines\"\n");

        Assert.Equal(3, csv.Rows.Count);
        Assert.Equal("Payroll, wages", csv.Rows[0]["memo"]);
        Assert.Equal("He said \"ok\"", csv.Rows[1]["memo"]);
        Assert.Equal("two\nlines", csv.Rows[2]["memo"]);
    }

    [Fact]
    public void Empty_values_stay_empty_strings_for_sql_to_judge()
    {
        var csv = CsvReader.Parse("t.csv", "a,b,c\n1,,3\n");

        Assert.Equal(string.Empty, csv.Rows[0]["b"]);
    }

    [Fact]
    public void A_row_with_the_wrong_field_count_names_its_line()
    {
        var error = Assert.Throws<InvalidDataException>(() => CsvReader.Parse("gl.csv", "a,b\n1,2\n1,2,3\n"));

        Assert.Contains("gl.csv line 3", error.Message, StringComparison.Ordinal);
    }

    [Fact]
    public void A_renamed_column_stops_the_run_with_the_column_name()
    {
        var csv = CsvReader.Parse("gl.csv", "journal,amount\nJE-1,10\n");

        var error = Assert.Throws<InvalidDataException>(() => csv.RequireColumns("journal_id", "amount"));

        Assert.Contains("journal_id", error.Message, StringComparison.Ordinal);
    }

    [Fact]
    public async Task The_sample_finance_files_carry_every_column_the_sync_needs()
    {
        var folder = Repo.Path("data", "finance");
        (await CsvReader.ReadFileAsync(Path.Combine(folder, "gl_labor.csv"), CancellationToken.None))
            .RequireColumns(Data.StagingWriter.LedgerColumns);
        (await CsvReader.ReadFileAsync(Path.Combine(folder, "cost_centers.csv"), CancellationToken.None))
            .RequireColumns(Data.StagingWriter.CostCenterColumns);
        (await CsvReader.ReadFileAsync(Path.Combine(folder, "position_budget.csv"), CancellationToken.None))
            .RequireColumns(Data.StagingWriter.PositionBudgetColumns);
    }
}
