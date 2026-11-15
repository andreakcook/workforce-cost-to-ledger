using System.Text.RegularExpressions;
using Microsoft.Data.SqlClient;

namespace WorkforceSync.Data;

/// <summary>
/// Creates the database if it is missing and runs sql/*.sql in name order. Every script is re-runnable
/// (CREATE OR ALTER, IF ... IS NULL, MERGE), so deploying twice is safe and is how upgrades ship.
/// </summary>
internal static partial class DatabaseDeployer
{
    [GeneratedRegex(@"^[A-Za-z][A-Za-z0-9_]{0,99}$")]
    private static partial Regex SafeName();

    [GeneratedRegex(@"^\s*GO\s*(?:--.*)?$", RegexOptions.Multiline | RegexOptions.IgnoreCase)]
    private static partial Regex BatchSeparator();

    public static async Task DeployAsync(string connectionString, string sqlFolder, CancellationToken cancellationToken)
    {
        var target = new SqlConnectionStringBuilder(connectionString);
        var database = target.InitialCatalog;
        if (!SafeName().IsMatch(database))
        {
            throw new ArgumentException($"Database name '{database}' must be letters, digits and underscores.", nameof(connectionString));
        }

        var master = new SqlConnectionStringBuilder(connectionString) { InitialCatalog = "master" };
        await using (var connection = new SqlConnection(master.ConnectionString))
        {
            await connection.OpenAsync(cancellationToken).ConfigureAwait(false);
            // The name is validated above and QUOTENAME'd here; CREATE DATABASE cannot take a parameter.
            await using var create = new SqlCommand(
                """
                IF DB_ID(@name) IS NULL
                BEGIN
                    DECLARE @sql NVARCHAR(400) = N'CREATE DATABASE ' + QUOTENAME(@name);
                    EXEC (@sql);
                    -- Readers (reports, the health check) never block the nightly sync, and the sync never blocks them.
                    SET @sql = N'ALTER DATABASE ' + QUOTENAME(@name) + N' SET READ_COMMITTED_SNAPSHOT ON WITH ROLLBACK IMMEDIATE';
                    EXEC (@sql);
                END
                """, connection);
            create.Parameters.AddWithValue("@name", database);
            await create.ExecuteNonQueryAsync(cancellationToken).ConfigureAwait(false);
        }

        var files = Directory.GetFiles(sqlFolder, "*.sql").Order(StringComparer.Ordinal).ToList();
        if (files.Count == 0)
        {
            throw new FileNotFoundException($"No .sql files in {sqlFolder}.");
        }
        await using var db = new SqlConnection(connectionString);
        await db.OpenAsync(cancellationToken).ConfigureAwait(false);
        foreach (var file in files)
        {
            var script = await File.ReadAllTextAsync(file, cancellationToken).ConfigureAwait(false);
            var batchNumber = 0;
            foreach (var batch in BatchSeparator().Split(script).Where(b => !string.IsNullOrWhiteSpace(b)))
            {
                batchNumber++;
                await using var command = new SqlCommand(batch, db) { CommandTimeout = 300 };
                try
                {
                    await command.ExecuteNonQueryAsync(cancellationToken).ConfigureAwait(false);
                }
                catch (SqlException ex)
                {
                    throw new InvalidOperationException($"{Path.GetFileName(file)} batch {batchNumber} failed at line {ex.LineNumber}: {ex.Message}", ex);
                }
            }
        }
    }

    /// <summary>Drops a database. Used by the tests for their throwaway databases only.</summary>
    public static async Task DropAsync(string connectionString, CancellationToken cancellationToken)
    {
        var database = new SqlConnectionStringBuilder(connectionString).InitialCatalog;
        if (!SafeName().IsMatch(database))
        {
            throw new ArgumentException($"Database name '{database}' is not safe to drop.", nameof(connectionString));
        }
        SqlConnection.ClearAllPools();
        var master = new SqlConnectionStringBuilder(connectionString) { InitialCatalog = "master" };
        await using var connection = new SqlConnection(master.ConnectionString);
        await connection.OpenAsync(cancellationToken).ConfigureAwait(false);
        await using var drop = new SqlCommand(
            """
            IF DB_ID(@name) IS NOT NULL
            BEGIN
                DECLARE @sql NVARCHAR(400) = N'ALTER DATABASE ' + QUOTENAME(@name) + N' SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE ' + QUOTENAME(@name);
                EXEC (@sql);
            END
            """, connection);
        drop.Parameters.AddWithValue("@name", database);
        await drop.ExecuteNonQueryAsync(cancellationToken).ConfigureAwait(false);
    }
}
