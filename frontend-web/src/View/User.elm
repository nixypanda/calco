module View.User exposing (status)

import Core.UserView exposing (UserView)


{-| The backend's name for the account's state, which is also what it shows.
-}
status : UserView -> String
status user =
    if user.isActive then
        "active"

    else
        "disabled"
