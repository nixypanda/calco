module Page.Settings.Landing exposing
    ( Model
    , Msg(..)
    , OutMsg(..)
    , dismissTransient
    , init
    , menuPlacementFor
    , subscriptions
    , update
    , view
    )

import Browser.Dom
import Browser.Events
import Data.Route exposing (Route(..))
import Element exposing (Element)
import I18n
import Task
import Time
import Translations.Ids exposing (TranslationId(..))
import Translations.Util exposing (Language(..))
import Ui.Button as Button
import Ui.Common as UiCommon
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Icon as Icon exposing (Icon)
import Ui.Input as UiInput
import Ui.Page as UiPage
import Ui.Surface as Surface
import Ui.Theme as Theme
import Ui.ThemeChoice
import Ui.Typography as Typography



-- MODEL


type alias Model =
    { languageOpen : Bool
    , languageActive : Maybe Language
    , languageMenuPlacement : UiInput.SelectMenuPlacement
    }


init : Model
init =
    { languageOpen = False
    , languageActive = Nothing
    , languageMenuPlacement = UiInput.MenuBelow
    }


{-| Navigation closes page-owned transient UI before the destination changes,
so tapping an already-active bottom-nav tab still dismisses the language menu.
-}
dismissTransient : Model -> Model
dismissTransient model =
    { model | languageOpen = False, languageActive = Nothing }



-- UPDATE


type Msg
    = ApiKeysClicked
    | AdminClicked
    | ThemePreferenceClicked Theme.Preference
    | LanguageDropdownToggled Language
    | LanguageDropdownClosed
    | LanguageActiveChanged (Maybe Language)
    | LanguageClicked Language
    | LanguageFocusCompleted
    | LanguageMenuGeometryChanged
    | LanguageMenuMeasured UiInput.SelectMenuPlacement
    | LogoutClicked


type OutMsg
    = NoOp
    | Navigate Route
    | SetThemePreference Theme.Preference
    | SetLanguage Language
    | Logout


update : Msg -> Model -> ( Model, Cmd Msg, OutMsg )
update msg model =
    case msg of
        ApiKeysClicked ->
            ( model, Cmd.none, Navigate SettingsApiKeys )

        AdminClicked ->
            ( model, Cmd.none, Navigate AdminDashboard )

        ThemePreferenceClicked preference ->
            ( model, Cmd.none, SetThemePreference preference )

        LanguageDropdownToggled currentLanguage ->
            if model.languageOpen then
                ( dismissTransient model
                , Cmd.none
                , NoOp
                )

            else
                ( { model | languageOpen = True, languageActive = Just currentLanguage }
                , measureLanguageMenu
                , NoOp
                )

        LanguageDropdownClosed ->
            ( dismissTransient model
            , Cmd.none
            , NoOp
            )

        LanguageActiveChanged language ->
            ( { model | languageActive = language }, Cmd.none, NoOp )

        LanguageClicked language ->
            ( dismissTransient model
            , focusLanguageTrigger
            , SetLanguage language
            )

        LanguageFocusCompleted ->
            ( model, Cmd.none, NoOp )

        LanguageMenuGeometryChanged ->
            ( model
            , if model.languageOpen then
                measureLanguageMenu

              else
                Cmd.none
            , NoOp
            )

        LanguageMenuMeasured placement ->
            ( { model | languageMenuPlacement = placement }, Cmd.none, NoOp )

        LogoutClicked ->
            ( model, Cmd.none, Logout )


{-| Two option rows, their padding, and the menu border, plus a little
headroom. The bottom clearance matches the Phone bottom nav.
-}
languageMenuEstimatedHeight : Int
languageMenuEstimatedHeight =
    100


bottomChromeClearance : Int
bottomChromeClearance =
    56


{-| Pure placement decision from the open trigger's document geometry and the
current scroll offset. `Browser.Dom.getElement` reports document-relative
coordinates, so the trigger's top must be converted into viewport space before
it is compared with the viewport height.

Opening below is preferred whenever that keeps the menu clear of the Phone
bottom nav. If only opening above can show the whole menu, use above. When
neither side can show it, use the side with more room so as much as possible
stays visible.

-}
menuPlacementFor :
    { viewportHeight : Float
    , viewportScrollY : Float
    , triggerTop : Float
    , triggerHeight : Float
    }
    -> UiInput.SelectMenuPlacement
menuPlacementFor bounds =
    let
        triggerTop : Float
        triggerTop =
            max 0 (bounds.triggerTop - bounds.viewportScrollY)

        spaceAbove : Float
        spaceAbove =
            triggerTop

        spaceBelow : Float
        spaceBelow =
            max 0 (bounds.viewportHeight - (triggerTop + bounds.triggerHeight))

        menuHeight : Float
        menuHeight =
            toFloat languageMenuEstimatedHeight

        clearsBottomNav : Bool
        clearsBottomNav =
            spaceBelow >= menuHeight + toFloat bottomChromeClearance

        fitsAbove : Bool
        fitsAbove =
            spaceAbove >= menuHeight
    in
    if clearsBottomNav then
        UiInput.MenuBelow

    else if fitsAbove then
        UiInput.MenuAbove

    else if spaceAbove > spaceBelow then
        UiInput.MenuAbove

    else
        UiInput.MenuBelow


measureLanguageMenu : Cmd Msg
measureLanguageMenu =
    Task.map2
        (\viewport trigger ->
            menuPlacementFor
                { viewportHeight = viewport.viewport.height
                , viewportScrollY = viewport.viewport.y
                , triggerTop = trigger.element.y
                , triggerHeight = trigger.element.height
                }
        )
        Browser.Dom.getViewport
        (Browser.Dom.getElement (UiInput.selectDropdownTriggerId languageDropdownId))
        |> Task.attempt (Result.withDefault UiInput.MenuBelow >> LanguageMenuMeasured)


focusLanguageTrigger : Cmd Msg
focusLanguageTrigger =
    Browser.Dom.focus (UiInput.selectDropdownTriggerId languageDropdownId)
        |> Task.attempt (\_ -> LanguageFocusCompleted)


{-| Re-measure the open menu when the viewport resizes and while it may be
scrolling. Elm's `Browser.Events` has no scroll subscription, and a global
scroll port would run for every route; a short-lived timer is scoped to the
open menu instead.
-}
subscriptions : Model -> Sub Msg
subscriptions model =
    if model.languageOpen then
        Sub.batch
            [ Browser.Events.onResize (\_ _ -> LanguageMenuGeometryChanged)
            , Time.every 200 (\_ -> LanguageMenuGeometryChanged)
            ]

    else
        Sub.none



-- VIEW


view : Env -> { isAdmin : Bool } -> Model -> Element Msg
view env viewer model =
    UiPage.pageContainer
        [ UiPage.titledHeader env
            { back = Nothing
            , title = I18n.t env.language TidTitleSettings
            , actions = []
            }
        , accessSection env viewer
        , preferencesSection env model
        , accountSection env
        ]


accessSection : Env -> { isAdmin : Bool } -> Element Msg
accessSection env viewer =
    Surface.section env.theme
        { header =
            Just
                (Typography.sectionTitle env.theme
                    (I18n.t env.language TidSettingsAccessTitle)
                )
        , body =
            navigationRow env
                { icon = Icon.Key
                , title = TidTitleApiKeys
                , summary = Just TidSettingsApiKeysSummary
                , onSelect = ApiKeysClicked
                }
                :: (if viewer.isAdmin then
                        [ Surface.hairline env.theme
                        , navigationRow env
                            { icon = Icon.Gear
                            , title = TidNavAdmin
                            , summary = Nothing
                            , onSelect = AdminClicked
                            }
                        ]

                    else
                        []
                   )
        , footer = Nothing
        }


navigationRow :
    Env
    ->
        { icon : Icon
        , title : TranslationId
        , summary : Maybe TranslationId
        , onSelect : Msg
        }
    -> Element Msg
navigationRow env config =
    Surface.listRow
        { onSelect = config.onSelect
        , leading =
            [ Icon.view { icon = config.icon, size = 20, color = env.theme.muted } ]
        , title =
            Typography.wrappedListItemTitle env.theme (I18n.t env.language config.title)
        , subtitle =
            case config.summary of
                Just summary ->
                    [ Typography.mutedBodyParagraph env.theme (I18n.t env.language summary) ]

                Nothing ->
                    []
        , trailing =
            [ Icon.view { icon = Icon.ChevronRight, size = 20, color = env.theme.muted } ]
        }


preferencesSection : Env -> Model -> Element Msg
preferencesSection env model =
    Surface.section env.theme
        { header =
            Just
                (Typography.sectionTitle env.theme
                    (I18n.t env.language TidSettingsPreferencesTitle)
                )
        , body =
            [ themeRow env
            , Surface.hairline env.theme
            , languageRow env model
            ]
        , footer = Nothing
        }


themeRow : Env -> Element Msg
themeRow env =
    if UiCommon.isSmall env.device then
        Surface.staticRow
            { leading = []
            , title =
                Typography.wrappedListItemTitle env.theme
                    (I18n.t env.language TidSettingsThemeTitle)
            , subtitle =
                [ Element.el
                    [ Element.width Element.fill
                    , Element.paddingEach
                        { top = DesignTokens.space8
                        , right = 0
                        , bottom = 0
                        , left = 0
                        }
                    ]
                    (themeControl env)
                ]
            , trailing = []
            }

    else
        Surface.staticRow
            { leading = []
            , title =
                Typography.wrappedListItemTitle env.theme
                    (I18n.t env.language TidSettingsThemeTitle)
            , subtitle =
                []
            , trailing =
                [ Element.el [ Element.width (Element.px 240) ]
                    (themeControl env)
                ]
            }


themeControl : Env -> Element Msg
themeControl env =
    Ui.ThemeChoice.view env.theme
        env.language
        ThemePreferenceClicked


languageDropdownId : String
languageDropdownId =
    "settings-language"


languageRow : Env -> Model -> Element Msg
languageRow env model =
    if UiCommon.isSmall env.device then
        Surface.staticRow
            { leading = []
            , title =
                Typography.wrappedListItemTitle env.theme
                    (I18n.t env.language TidSettingsLanguageTitle)
            , subtitle =
                [ Element.el
                    [ Element.width Element.fill
                    , Element.paddingEach
                        { top = DesignTokens.space8
                        , right = 0
                        , bottom = 0
                        , left = 0
                        }
                    ]
                    (languageControl env model)
                ]
            , trailing = []
            }

    else
        Surface.staticRow
            { leading = []
            , title =
                Typography.wrappedListItemTitle env.theme
                    (I18n.t env.language TidSettingsLanguageTitle)
            , subtitle =
                []
            , trailing =
                [ Element.el [ Element.width (Element.px 200) ]
                    (languageControl env model)
                ]
            }


languageControl : Env -> Model -> Element Msg
languageControl env model =
    UiInput.selectDropdownLabelHidden env.device
        env.theme
        env.language
        { id = languageDropdownId
        , label = I18n.t env.language TidSettingsLanguageTitle
        , selected = env.language
        , options =
            [ ( EN_US, I18n.languageName EN_US )
            , ( HI_IN, I18n.languageName HI_IN )
            ]
        , onChange = LanguageClicked
        , isOpen = model.languageOpen
        , onToggle = LanguageDropdownToggled env.language
        , active = model.languageActive
        , onActiveChanged = LanguageActiveChanged
        , onClose = LanguageDropdownClosed
        , menuPlacement = model.languageMenuPlacement
        }


accountSection : Env -> Element Msg
accountSection env =
    Surface.section env.theme
        { header =
            Just
                (Typography.sectionTitle env.theme
                    (I18n.t env.language TidSettingsAccountTitle)
                )
        , body =
            [ Button.textButton env.device
                env.theme
                { tone = Button.DestructiveGhost
                , width = Button.FullWidth
                , label = I18n.t env.language TidNavLogout
                , onPress = LogoutClicked
                , submitState = Nothing
                , submittingLabel = Nothing
                , trailing = Nothing
                }
            ]
        , footer = Nothing
        }
