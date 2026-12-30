module Page.Users.CreateUser exposing (subscriptions, view)

import Action exposing (Action(..))
import Core.CreateUserEvent as CreateUserEvent exposing (CreateUserEvent)
import Core.CreateUserView exposing (CreateUserView)
import Data.Route as Route
import Element exposing (Element)
import I18n
import Lib.EnterKey as EnterKey
import Translations.Ids exposing (TranslationId(..))
import Ui.Button as Button
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Input as UiInput
import Ui.Page as UiPage
import Ui.Surface as Surface


subscriptions : CreateUserView -> Sub (Action CreateUserEvent)
subscriptions page =
    if page.busy then
        Sub.none

    else
        EnterKey.onEnterInField (Send CreateUserEvent.Submit)


view : Env -> CreateUserView -> Element (Action CreateUserEvent)
view env page =
    UiPage.pageContainer
        [ UiPage.titledHeaderLink env
            { backHref = Route.routeToPath Route.AdminDashboard
            , backTitle = I18n.t env.language TidNavBack
            , title = I18n.t env.language TidTitleCreateUser
            , actions = []
            }
        , Feedback.maybeErrorBanner env.theme page.error
        , Surface.formSection env.theme
            (I18n.t env.language TidUsersCredentials)
            [ UiInput.input env.theme
                { label = I18n.t env.language TidCommonUsername
                , value = page.username
                , onChange = Send << CreateUserEvent.Username
                }
            , UiInput.input env.theme
                { label = I18n.t env.language TidCommonDisplayName
                , value = page.displayName
                , onChange = Send << CreateUserEvent.DisplayName
                }
            , UiInput.passwordInput env.theme
                { label = I18n.t env.language TidUsersInitialPassword
                , value = page.password
                , onChange = Send << CreateUserEvent.Password
                }
            ]
        , Button.textButton env.device
            env.theme
            { tone = Button.Primary
            , width = Button.FullWidth
            , label = I18n.t env.language TidCommonSave
            , onPress = Send CreateUserEvent.Submit
            , submitState = Just (Button.submittingOrIdle page.busy)
            , submittingLabel = Just (I18n.t env.language TidCommonSaving)
            , trailing = Nothing
            }
        ]
