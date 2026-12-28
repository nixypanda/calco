# Deciding what each food is

`decisions.csv` has one row per food, where a food is one MFP name, brand and unit. The scripts add rows and never change yours. Don't edit `key` or the `mfp_` columns, and don't let a spreadsheet app save the file: it can change IDs and dates.

| Column | Fill in |
| --- | --- |
| `action` | `catalog`, `custom`, `adhoc` or `skip` |
| `status` | `proposed`, then `approved` once the user agrees |
| `catalog_id` | the CalCo food id, for `catalog` |
| `same_as` | for `custom`: the `key` of another custom food this one is the same as |
| `food_name`, `food_brand` | for `custom` and `adhoc`: a clear name. Blank `food_name` uses MFP's. `food_brand` is blank unless you set it |
| `grams_per_unit` | grams in **one** MFP unit. Leave blank when `mfp_unit` is `g` |
| `grams_source` | `known` (label, the user weighed it, or a catalog serving) or `estimated` |
| `fix_kcal`, `fix_protein_g`, `fix_carbs_g`, `fix_fat_g` | corrected value for the amount in `basis`. Blank keeps MFP's |
| `note` | why, in a few words |

`basis` is `100 g`, `100 ml`, or `1` of any other unit. The `mfp_` nutrients and the `fix_` columns use it.

## Choosing an action

1. **`catalog`** when a CalCo food is really the same thing. Compare all three:
   - **Name:** same food in the same state. Raw and cooked rice, or whole and skimmed milk, are different foods.
   - **Nutrition:** calories and each macro per 100 g within about 15%. For foods without a weight, `search.py` prints the weight at which the calories would agree. It must be a believable weight for one unit, and the macros must fit too.
   - **Serving:** the weight you will use is believable for that unit.

   A matching name alone is never enough. CalCo uses the catalog's nutrients, so a poor match changes the user's history.
2. **`custom`** for foods the user eats repeatedly and the catalog lacks. **Every CalCo user can see custom foods**, so give them a clear name ("Homemade moong dal", not "Homemade") without personal details.
3. **`adhoc`** for one-offs and anything not worth sharing. It keeps MFP's nutrients exactly and needs no weight.
4. **`skip`** only when the user wants the entries gone.

## Searching

One search with MFP's name often misses. Before deciding that the catalog lacks a food, try the plain food without brand, amount or cooking words, other spellings, and its name in the user's language and in English ("jeera", "cumin"). Fix obvious misspellings. Vary the query, not the standard for a match.

## Weights

Many MFP foods have no weight: `1 bowl`, `1 scoop`, `1 medium`.

- For `custom`, estimate a realistic weight and mark it `estimated`. Logged calories stay right whatever the estimate, because the same weight is used in both directions. It matters only to someone who later logs the food in grams.
- For `catalog`, the weight decides the calories. Use a catalog serving or a label if there is one. Otherwise ask the user, and suggest a value.
- If the user also logged the same food in grams, those entries give the weight: calories of one unit, divided by calories per gram. Check that the result is believable.
- Household measures (bowl, plate, katori) differ between homes. Ask once what the user's hold, then reuse the answer.
- For `ml`, `grams_per_unit` is the weight of 1 ml: about 1 for water, milk and beer, 0.92 for oil, 1.4 for honey.

## Problems you will see

| Flag or symptom | What to do |
| --- | --- |
| `no FAT_G in any entry` | MFP left it blank. Find the value from the label or a similar catalog food and propose it in `fix_fat_g`. Enter 0 only if it really is zero. |
| fat and protein both 0 in a food with many calories | Probably missing, not zero. Propose values from a label or a similar catalog food. |
| calories do not fit the macros | Normal for alcohol, whose calories are not in any macro, and for high-fibre foods. Otherwise one value is wrong, more often a macro than the calories: propose a fix and say which value you distrust. Never scale macros just to make the sum fit. |
| impossible calories per gram | The unit is not really grams, often a serving mislabelled as `g`. Prefer `adhoc`, or ask what one serving weighed. |
| calories per amount differ between entries | MFP's food changed over time, or two foods share a name. `adhoc` keeps every entry exact. |
| vague names ("Homemade", "Regular", "Steamed") | Ask the user what it was. Show calories, meal and typical amount as a hint. |
| one entry that is several foods ("5 egg whites and 1 egg") | Keep it as one `custom` or `adhoc` food with a clear name. |
| the same food in two units, or misspelled twice | Make one of them `custom` and point the others at it with `same_as`. Each still needs its own `grams_per_unit`. |
| possible repeats | Often real: two portions in one meal. Ask before using `--drop-entry`. |
