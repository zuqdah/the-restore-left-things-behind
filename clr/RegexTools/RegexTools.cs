using System.Data.SqlTypes;
using System.Text.RegularExpressions;
using Microsoft.SqlServer.Server;

/// <summary>
/// The classic reason a database carries a CLR assembly: T-SQL has no regular
/// expressions. SAFE permission set -- no file, network or registry access.
/// </summary>
public static class RegexTools
{
    [SqlFunction(IsDeterministic = true, IsPrecise = true)]
    public static SqlBoolean IsMatch(SqlString input, SqlString pattern)
    {
        if (input.IsNull || pattern.IsNull)
        {
            return SqlBoolean.Null;
        }

        return Regex.IsMatch(input.Value, pattern.Value, RegexOptions.CultureInvariant);
    }
}
