module Support.Fixtures exposing (date)

{-| A date from its canonical text.
-}

import Lib.Date as LocalDate exposing (LocalDate)
import Time


{-| Parse a canonical `YYYY-MM-DD` string. Invalid input falls back to the
Unix epoch so a test fixture can never loop forever; callers that care about a
specific date should construct it explicitly.
-}
date : String -> LocalDate
date raw =
    case LocalDate.fromString raw of
        Just value ->
            value

        Nothing ->
            epoch


epoch : LocalDate
epoch =
    LocalDate.fromPosix Time.utc (Time.millisToPosix 0)
