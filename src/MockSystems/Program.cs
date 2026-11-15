using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Nodes;
using Microsoft.Extensions.Options;
using MockSystems;

// Stand-ins for two cloud systems an employer runs side by side: an HRIS (who works here) and a payroll provider
// (who gets paid). Each has its own OAuth 2.0 client credentials, its own short-lived tokens and its own ids.
// They behave the way real vendor APIs do: paged results and the occasional 429 or 503 a client must ride out.
// Everything served is fictional sample data.
var builder = WebApplication.CreateBuilder(args);
builder.Services.AddOptions<MockSystemsOptions>()
    .Bind(builder.Configuration.GetSection(MockSystemsOptions.Section))
    .Validate(o => o.Hris.IsComplete && o.Payroll.IsComplete,
              "Set MockSystems__Hris__ClientId/ClientSecret and MockSystems__Payroll__ClientId/ClientSecret (environment variables).")
    .ValidateOnStart();
builder.Services.AddSingleton(TimeProvider.System);
builder.Services.AddSingleton<SampleDataStore>();
builder.Services.AddSingleton<TokenStore>();
builder.Services.AddSingleton<FaultInjector>();

var app = builder.Build();

MapTokenEndpoint(app, "hris", o => o.Hris);
MapTokenEndpoint(app, "payroll", o => o.Payroll);

var hris = app.MapGroup("/hris/v1").AddEndpointFilter(RequireToken("hris"));
hris.MapGet("/employees", (SampleDataStore store, int? page, int? pageSize, DateTimeOffset? updatedSince, IOptions<MockSystemsOptions> options) =>
    Paged(store.Employees.Where(e => updatedSince is null
        || DateTimeOffset.Parse(e["updatedAt"]!.GetValue<string>(), CultureInfo.InvariantCulture) > updatedSince),
        page, pageSize, options.Value.MaxPageSize));

var payroll = app.MapGroup("/payroll/v1").AddEndpointFilter(RequireToken("payroll"));
payroll.MapGet("/workers", (SampleDataStore store, int? page, int? pageSize, IOptions<MockSystemsOptions> options) =>
    Paged(store.Workers, page, pageSize, options.Value.MaxPageSize));
payroll.MapGet("/timecards", (SampleDataStore store, int? page, int? pageSize, DateOnly? weekEndingFrom, DateOnly? weekEndingTo, IOptions<MockSystemsOptions> options) =>
    Paged(store.Timecards.Where(t =>
    {
        var week = DateOnly.Parse(t["weekEnding"]!.GetValue<string>(), CultureInfo.InvariantCulture);
        return (weekEndingFrom is null || week >= weekEndingFrom) && (weekEndingTo is null || week <= weekEndingTo);
    }), page, pageSize, options.Value.MaxPageSize));
payroll.MapGet("/pay-runs", (SampleDataStore store, int? page, int? pageSize, IOptions<MockSystemsOptions> options) =>
    Paged(store.PayRuns, page, pageSize, options.Value.MaxPageSize));
payroll.MapGet("/pay-runs/{payRunId}/lines", (string payRunId, SampleDataStore store, int? page, int? pageSize, IOptions<MockSystemsOptions> options) =>
    store.PayRuns.Any(r => r["payRunId"]!.GetValue<string>() == payRunId)
        ? Paged(store.PayLines.Where(l => l["payRunId"]!.GetValue<string>() == payRunId), page, pageSize, options.Value.MaxPageSize)
        : Results.Json(new { error = "not_found" }, statusCode: StatusCodes.Status404NotFound));

app.Run();

static void MapTokenEndpoint(WebApplication app, string audience, Func<MockSystemsOptions, ClientCredentials> credentials) =>
    app.MapPost($"/{audience}/oauth2/token", async (HttpRequest request, TokenStore tokens, IOptions<MockSystemsOptions> options) =>
    {
        var form = await request.ReadFormAsync();
        if (!string.Equals(form["grant_type"], "client_credentials", StringComparison.Ordinal))
        {
            return Results.Json(new { error = "unsupported_grant_type" }, statusCode: StatusCodes.Status400BadRequest);
        }
        var (clientId, clientSecret) = ReadClientCredentials(request, form);
        var expected = credentials(options.Value);
        if (!FixedTimeEquals(clientId, expected.ClientId) || !FixedTimeEquals(clientSecret, expected.ClientSecret))
        {
            return Results.Json(new { error = "invalid_client" }, statusCode: StatusCodes.Status401Unauthorized);
        }
        var issued = tokens.Issue(audience);
        return Results.Json(new { access_token = issued.Value, token_type = "Bearer", expires_in = (int)issued.Lifetime.TotalSeconds });
    });

// A token from one system is no good at the other: each API checks the audience it was issued for.
static Func<EndpointFilterInvocationContext, EndpointFilterDelegate, ValueTask<object?>> RequireToken(string audience) =>
    async (context, next) =>
    {
        var http = context.HttpContext;
        var header = http.Request.Headers.Authorization.ToString();
        var token = header.StartsWith("Bearer ", StringComparison.Ordinal) ? header["Bearer ".Length..] : null;
        if (token is null || !http.RequestServices.GetRequiredService<TokenStore>().TryUse(token, audience))
        {
            http.Response.Headers.WWWAuthenticate = "Bearer error=\"invalid_token\"";
            return Results.Json(new { error = "invalid_token" }, statusCode: StatusCodes.Status401Unauthorized);
        }
        var fault = http.RequestServices.GetRequiredService<FaultInjector>().NextFault();
        if (fault == StatusCodes.Status429TooManyRequests)
        {
            http.Response.Headers.RetryAfter = "1";
            return Results.Json(new { error = "rate_limited" }, statusCode: fault);
        }
        if (fault != 0)
        {
            return Results.Json(new { error = "temporarily_unavailable" }, statusCode: fault);
        }
        return await next(context);
    };

static IResult Paged(IEnumerable<JsonObject> rows, int? page, int? pageSize, int maxPageSize)
{
    var size = Math.Clamp(pageSize ?? 100, 1, maxPageSize);
    var number = Math.Max(page ?? 1, 1);
    var all = rows.ToList();
    var totalPages = Math.Max(1, (int)Math.Ceiling(all.Count / (double)size));
    return Results.Json(new { data = all.Skip((number - 1) * size).Take(size), page = number, pageSize = size, totalCount = all.Count, totalPages });
}

static (string? ClientId, string? ClientSecret) ReadClientCredentials(HttpRequest request, IFormCollection form)
{
    var header = request.Headers.Authorization.ToString();
    if (header.StartsWith("Basic ", StringComparison.Ordinal))
    {
        var decoded = Encoding.UTF8.GetString(Convert.FromBase64String(header["Basic ".Length..]));
        var colon = decoded.IndexOf(':', StringComparison.Ordinal);
        if (colon > 0)
        {
            return (Uri.UnescapeDataString(decoded[..colon]), Uri.UnescapeDataString(decoded[(colon + 1)..]));
        }
    }
    return (form["client_id"], form["client_secret"]);
}

static bool FixedTimeEquals(string? actual, string expected) =>
    actual is not null && CryptographicOperations.FixedTimeEquals(Encoding.UTF8.GetBytes(actual), Encoding.UTF8.GetBytes(expected));
