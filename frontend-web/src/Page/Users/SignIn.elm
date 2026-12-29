module Page.Users.SignIn exposing (subscriptions, view)

{-| Signing in, and creating the first admin.
-}

import Action exposing (Action(..))
import Core.SignInEvent as SignInEvent exposing (SignInEvent)
import Core.SignInView exposing (SignInView)
import Element exposing (Element)
import I18n
import Lib.EnterKey as EnterKey
import Translations.Ids exposing (TranslationId(..))
import Ui.Button as Button
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Input as UiInput
import Ui.Ringo as Ringo
import Ui.Surface as Surface
import Ui.Typography as Typography


subscriptions : SignInView -> Sub (Action SignInEvent)
subscriptions page =
    if page.busy then
        Sub.none

    else
        EnterKey.onEnterInField (Send SignInEvent.Submit)


{-| Only the first-admin form explains itself, and it stands without Ringo.
-}
view : Env -> SignInView -> Element (Action SignInEvent)
view env page =
    if page.description /= Nothing then
        form env page

    else
        Element.column
            [ Element.width Element.fill
            , Element.height Element.fill
            , Element.spacing DesignTokens.space16
            ]
            [ Element.el [ Element.centerX ]
                (Ringo.view env.theme
                    (Ringo.config
                        (if page.expired then
                            Ringo.SignedOut

                         else
                            Ringo.Idle
                        )
                        96
                    )
                )
            , if page.expired then
                Feedback.infoBanner env.theme (I18n.t env.language TidLoginSessionExpired)

              else
                Element.none
            , form env page
            ]


form : Env -> SignInView -> Element (Action SignInEvent)
form env page =
    Element.el
        [ Element.centerX
        , Element.centerY
        , Element.width (Element.fill |> Element.maximum 420)
        , Element.padding DesignTokens.space16
        ]
        (Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
            [ Surface.section env.theme
                { header = Just (Typography.subsectionTitle env.theme page.title)
                , body =
                    [ Typography.maybeMutedParagraph env.theme page.description
                    , UiInput.input env.theme
                        { label = I18n.t env.language TidCommonUsername
                        , value = page.username
                        , onChange = Send << SignInEvent.Username
                        }
                    , UiInput.passwordInput env.theme
                        { label = I18n.t env.language TidCommonPassword
                        , value = page.password
                        , onChange = Send << SignInEvent.Password
                        }
                    , Feedback.maybeErrorBanner env.theme page.error
                    ]
                , footer = Nothing
                }
            , Button.textButton env.device
                env.theme
                { tone = Button.Primary
                , width = Button.FullWidth
                , label = page.submit
                , onPress = Send SignInEvent.Submit
                , submitState = Just (Button.submittingOrIdle page.busy)
                , submittingLabel = Just page.submit
                , trailing = Nothing
                }
            ]
        )
