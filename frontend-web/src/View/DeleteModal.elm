module View.DeleteModal exposing (confirmModalView)

import Element exposing (Element)
import I18n
import Translations.Ids exposing (TranslationId(..))
import Ui.Button as Button
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Typography as Typography


confirmModalView :
    Env
    ->
        { title : String
        , description : String
        , confirmLabel : String
        , pendingLabel : String
        , onCancel : msg
        , onConfirm : msg
        }
    -> { pending : Bool, error : Maybe String }
    -> Element msg
confirmModalView env config state =
    Feedback.modalOverlay env.theme
        { title = config.title
        , body =
            [ Typography.mutedParagraph env.theme config.description
            , Feedback.maybeErrorBanner env.theme state.error
            ]
        , actions =
            Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
                [ Element.el [ Element.width Element.fill ]
                    (Button.textButton env.device
                        env.theme
                        { tone = Button.Primary
                        , width = Button.FullWidth
                        , label = I18n.t env.language TidCommonCancel
                        , onPress = config.onCancel
                        , submitState =
                            Just
                                (if state.pending then
                                    Button.Disabled

                                 else
                                    Button.Idle
                                )
                        , submittingLabel = Nothing
                        , trailing = Nothing
                        }
                    )
                , Element.el [ Element.width Element.fill ]
                    (Button.textButton env.device
                        env.theme
                        { tone = Button.Destructive
                        , width = Button.FullWidth
                        , label = config.confirmLabel
                        , onPress = config.onConfirm
                        , submitState =
                            Just
                                (if state.pending then
                                    Button.Submitting

                                 else
                                    Button.Idle
                                )
                        , submittingLabel = Just config.pendingLabel
                        , trailing = Nothing
                        }
                    )
                ]
        , onBackgroundPress = Just config.onCancel
        }
