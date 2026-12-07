# Write a JSON import file

Create a `.json` file to load scopes into Tracemap. Start with the example below, or edit a file from **Settings → Scopes → ⋯ → Export Scopes…**.

Importing replaces all your scopes. Tracemap asks you to confirm and backs up the existing file before replacing it. Export first if you want a backup you can choose yourself.

## Create and import scopes

1. Save the example below as `Tracemap Scopes.json`.
2. Replace `my-grafana` with your authenticated gcx context, and the data source UID and matchers with your own.
3. Give each scope a unique UUID. Run `uuidgen` in Terminal to generate one.
4. Choose **Settings → Scopes → ⋯ → Import Scopes…**, select the file, and confirm **Replace**.

To find your context names and data source UIDs:

```bash
gcx config list-contexts
```

```bash
gcx datasources list --type tempo --context my-grafana
```

```json
{
  "version": 1,
  "scopes": [
    {
      "id": "D74453B8-06B6-4AD8-870F-9A10B8FA9AA1",
      "name": "Payments Production",
      "context": "my-grafana",
      "datasourceUID": "my-tempo",
      "datasourceName": "Tempo",
      "matchers": [
        {
          "label": "resource.k8s.namespace.name",
          "operator": "=",
          "value": "payments"
        }
      ]
    },
    {
      "id": "854CE85C-F6CE-4C4A-A293-8201089B79BF",
      "name": "Checkout, all regions",
      "context": "my-grafana",
      "datasourceUID": "my-tempo",
      "datasourceName": "Tempo",
      "matchers": [
        {
          "label": "resource.k8s.namespace.name",
          "operator": "=~",
          "value": "checkout|cart"
        },
        {
          "label": "resource.k8s.cluster.name",
          "operator": "!=",
          "value": "test"
        }
      ]
    }
  ]
}
```

These matchers depend on labels in your data. A valid import does not guarantee that a scope returns results.

## File fields

All fields are required. Field names are case-sensitive.

| Field | JSON type | Accepted values |
| --- | --- | --- |
| `version` | Integer | Must be `1`. |
| `scopes` | Array of scope objects | An empty array is valid and removes every scope. |

## Scope fields

Every scope field is required except `datasourceName`.

| Field | JSON type | Accepted values |
| --- | --- | --- |
| `id` | String | A valid UUID, unique within the file. Keep it when editing a scope, so a selected scope stays selected. |
| `name` | String | Shown in the scope menu. Must not be blank. |
| `context` | String | A gcx context name. Must not be empty. |
| `datasourceUID` | String | The UID of a Tempo data source, not its display name. Letters, digits, and `_ . : -` only. |
| `datasourceName` | String | Optional. Display only. Defaults to the UID. |
| `matchers` | Array of matcher objects | At least one. All of them are sent with every query. |

## Matcher fields

| Field | JSON type | Accepted values |
| --- | --- | --- |
| `label` | String | A TraceQL attribute that starts with `resource.` or `span.`. |
| `operator` | String | `"="`, `"!="`, `"=~"`, or `"!~"`. |
| `value` | String | The value or regular expression. No control characters. |

At least one matcher must narrow the data: an `=` with a value, or an `=~` that does not match everything. `!=` and `!~` alone are refused, and so is `=~ ".*"`.

The file contains scope definitions only. It does not contain credentials, query results, mapping settings, or the gcx executable path. Unknown fields are ignored and are not retained when scopes are saved or exported.

## Fix import problems

- **Not a scopes file:** Include every required field with the type listed above, and no comments or trailing commas.
- **Unsupported version:** Set `version` to `1`.
- **Same id:** Give each scope its own UUID.
- **A scope cannot be imported:** The message names the scope and the rule it breaks. One bad scope refuses the whole file.
- **Import succeeds but loading fails:** Check your gcx authentication, context, data source UID, and labels. Import validates the file without contacting Grafana.

A refused file leaves your scopes unchanged. A successful replacement stores a backup named `scopes-backup-<UUID>.json` beside `scopes.json` in `~/Library/Application Support/Tracemap`.
