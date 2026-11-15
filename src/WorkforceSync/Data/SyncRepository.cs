using System.Data;
using Microsoft.Data.SqlClient;
using WorkforceSync.Sources;

namespace WorkforceSync.Data;

internal sealed record SyncRunSummary(int SyncRunId, string Status, int? RowsStaged, int? RowsInserted, int? RowsUpdated,
    int? RowsRejected, int? PagesFetched, int? HttpRetries, int? TokenRequests, string? Message);

/// <summary>The run log and the one call that moves a staged run into core. All SQL lives in stored procedures.</summary>
internal sealed class SyncRepository(string connectionString)
{
    public async Task<int> StartRunAsync(string sourceLabel, CancellationToken cancellationToken)
    {
        await using var connection = await OpenAsync(cancellationToken).ConfigureAwait(false);
        await using var command = Procedure(connection, "etl.usp_start_sync_run");
        command.Parameters.Add(new SqlParameter("@source_label", SqlDbType.NVarChar, 200) { Value = sourceLabel });
        var id = command.Parameters.Add(new SqlParameter("@sync_run_id", SqlDbType.Int) { Direction = ParameterDirection.Output });
        await command.ExecuteNonQueryAsync(cancellationToken).ConfigureAwait(false);
        return (int)id.Value;
    }

    /// <summary>One transaction in SQL: upserts, allocation, reconciliation. A failure rolls all of it back.</summary>
    public async Task ApplyAsync(int syncRunId, CancellationToken cancellationToken)
    {
        await using var connection = await OpenAsync(cancellationToken).ConfigureAwait(false);
        await using var command = Procedure(connection, "etl.usp_apply_sync_run");
        command.CommandTimeout = 600;
        command.Parameters.Add(new SqlParameter("@sync_run_id", SqlDbType.Int) { Value = syncRunId });
        await command.ExecuteNonQueryAsync(cancellationToken).ConfigureAwait(false);
    }

    public async Task FinishAsync(int syncRunId, string status, SyncMetrics metrics, string? message, CancellationToken cancellationToken)
    {
        await using var connection = await OpenAsync(cancellationToken).ConfigureAwait(false);
        await using var command = Procedure(connection, "etl.usp_finish_sync_run");
        command.Parameters.Add(new SqlParameter("@sync_run_id", SqlDbType.Int) { Value = syncRunId });
        command.Parameters.Add(new SqlParameter("@status", SqlDbType.VarChar, 12) { Value = status });
        command.Parameters.Add(new SqlParameter("@pages_fetched", SqlDbType.Int) { Value = metrics.PagesFetched });
        command.Parameters.Add(new SqlParameter("@http_retries", SqlDbType.Int) { Value = metrics.HttpRetries });
        command.Parameters.Add(new SqlParameter("@token_requests", SqlDbType.Int) { Value = metrics.TokenRequests });
        command.Parameters.Add(new SqlParameter("@message", SqlDbType.NVarChar, 2000)
        {
            Value = message is null ? DBNull.Value : message.Length > 2000 ? message[..2000] : message,
        });
        await command.ExecuteNonQueryAsync(cancellationToken).ConfigureAwait(false);
    }

    public async Task<SyncRunSummary> GetRunAsync(int syncRunId, CancellationToken cancellationToken)
    {
        await using var connection = await OpenAsync(cancellationToken).ConfigureAwait(false);
        await using var command = new SqlCommand(
            """
            SELECT sync_run_id, status, rows_staged, rows_inserted, rows_updated, rows_rejected,
                   pages_fetched, http_retries, token_requests, message
            FROM etl.sync_run WHERE sync_run_id = @id
            """, connection);
        command.Parameters.Add(new SqlParameter("@id", SqlDbType.Int) { Value = syncRunId });
        await using var reader = await command.ExecuteReaderAsync(cancellationToken).ConfigureAwait(false);
        if (!await reader.ReadAsync(cancellationToken).ConfigureAwait(false))
        {
            throw new InvalidOperationException($"Sync run {syncRunId} not found.");
        }
        return new SyncRunSummary(reader.GetInt32(0), reader.GetString(1), NullableInt(reader, 2), NullableInt(reader, 3),
            NullableInt(reader, 4), NullableInt(reader, 5), NullableInt(reader, 6), NullableInt(reader, 7), NullableInt(reader, 8),
            reader.IsDBNull(9) ? null : reader.GetString(9));
    }

    private static int? NullableInt(SqlDataReader reader, int ordinal) => reader.IsDBNull(ordinal) ? null : reader.GetInt32(ordinal);

    private async Task<SqlConnection> OpenAsync(CancellationToken cancellationToken)
    {
        var connection = new SqlConnection(connectionString);
        await connection.OpenAsync(cancellationToken).ConfigureAwait(false);
        return connection;
    }

    private static SqlCommand Procedure(SqlConnection connection, string name) =>
        new(name, connection) { CommandType = CommandType.StoredProcedure };
}
