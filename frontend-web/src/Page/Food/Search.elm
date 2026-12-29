module Page.Food.Search exposing (view)

import Action exposing (Action(..))
import Core.BarcodeScanner as BarcodeScanner exposing (BarcodeScanner)
import Core.ChipState as ChipState
import Core.ChipView exposing (ChipView)
import Core.Problem exposing (Problem)
import Core.RecentView exposing (RecentView)
import Core.ResultView exposing (ResultView)
import Core.SearchBody as SearchBody
import Core.SearchEvent as SearchEvent exposing (SearchEvent)
import Core.SearchScope as SearchScope exposing (SearchScope)
import Core.SearchView exposing (SearchView)
import Core.Status as Status exposing (Status)
import Element exposing (Element)
import Element.Background as Background
import Element.Border as Border
import Element.Font as Font
import Element.Input as Input
import Html.Attributes
import Html.Events
import I18n
import Json.Decode as Decode
import Translations.Ids exposing (TranslationId(..))
import Translations.Util exposing (Language)
import Ui.Button as Button
import Ui.Common as UiCommon
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Icon as Icon
import Ui.Input as UiInput
import Ui.Page as UiPage
import Ui.Skeleton as Skeleton
import Ui.Surface as Surface
import Ui.Theme exposing (Theme)
import Ui.Typography as Typography
import View.BarcodeScanner as Camera
import View.Problem as Problem
import View.Product as Product
import View.Search as SearchView


view : Env -> Maybe String -> SearchView -> Element (Action SearchEvent)
view env menu page =
    Element.column
        [ Element.width Element.fill
        , Element.height Element.fill
        , Element.spacing DesignTokens.space16
        ]
        (UiPage.titledHeader env
            { back = Nothing
            , title = I18n.t env.language TidNavSearch
            , actions = []
            }
            :: searchInputView env menu page
            :: bodyView env page
            :: (if page.offersAdHoc then
                    [ adHocLogView env ]

                else
                    []
               )
        )


searchInputView : Env -> Maybe String -> SearchView -> Element (Action SearchEvent)
searchInputView env menu page =
    Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space16
        , UiCommon.testId "search-controls"
        ]
        [ scopeControl env page.scope
        , case page.body of
            SearchBody.Barcode barcode ->
                barcodeInputView env barcode

            _ ->
                textSearchInputView env menu page
        ]


textSearchInputView : Env -> Maybe String -> SearchView -> Element (Action SearchEvent)
textSearchInputView env menu page =
    SearchView.searchInput env
        { id = "food-search-completions"
        , onChange = SearchEvent.Query
        , text = page.query
        , label = UiInput.LabelInside page.prompt
        , completions = page.completions
        , highlighted = menu
        , onComplete = SearchEvent.Complete
        }


barcodeInputView :
    Env
    -> { barcode | code : String, scanner : BarcodeScanner, lookingUp : Bool }
    -> Element (Action SearchEvent)
barcodeInputView env barcode =
    let
        input : Element (Action SearchEvent)
        input =
            UiInput.searchInput env.theme
                { onChange = Send << SearchEvent.Barcode
                , text = barcode.code
                , label = UiInput.LabelInside (I18n.t env.language TidFoodSearchEnterBarcode)
                , extraAttrs =
                    [ onEnterSubmit (Send SearchEvent.LookUpBarcode)
                    , UiInput.numericInputMode
                    ]
                }

        searchButton : Element (Action SearchEvent)
        searchButton =
            Button.textButton env.device
                env.theme
                { tone = Button.Ghost
                , width = Button.FullWidth
                , label = I18n.t env.language TidNavSearch
                , onPress = Send SearchEvent.LookUpBarcode
                , submitState =
                    Just
                        (if barcode.lookingUp then
                            Button.Submitting

                         else if String.isEmpty (String.trim barcode.code) then
                            Button.Disabled

                         else
                            Button.Idle
                        )
                , submittingLabel = Just (I18n.t env.language TidFoodSearchSearching)
                , trailing = Nothing
                }

        scanButton : Element (Action SearchEvent)
        scanButton =
            case barcode.scanner of
                BarcodeScanner.Starting ->
                    Button.textButton env.device
                        env.theme
                        { tone = Button.Primary
                        , width = Button.FullWidth
                        , label = I18n.t env.language TidFoodSearchScan
                        , onPress = Send SearchEvent.Scan
                        , submitState = Just Button.Submitting
                        , submittingLabel = Just (I18n.t env.language TidFoodSearchStarting)
                        , trailing = Nothing
                        }

                BarcodeScanner.Scanning ->
                    Button.textButton env.device
                        env.theme
                        { tone = Button.Destructive
                        , width = Button.FullWidth
                        , label = I18n.t env.language TidCommonCancel
                        , onPress = Send SearchEvent.CancelScan
                        , submitState = Nothing
                        , submittingLabel = Nothing
                        , trailing = Nothing
                        }

                _ ->
                    Button.textButton env.device
                        env.theme
                        { tone = Button.Primary
                        , width = Button.FullWidth
                        , label = I18n.t env.language TidFoodSearchScan
                        , onPress = Send SearchEvent.Scan
                        , submitState = Just Button.Idle
                        , submittingLabel = Just (I18n.t env.language TidFoodSearchStarting)
                        , trailing = Nothing
                        }

        controls : Element (Action SearchEvent)
        controls =
            Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
                [ scanButton, searchButton ]

        inputRow : Element (Action SearchEvent)
        inputRow =
            Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
                [ input, controls ]
    in
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
        (inputRow :: barcodeScannerStateView env barcode.scanner)


barcodeScannerStateView : Env -> BarcodeScanner -> List (Element msg)
barcodeScannerStateView env scanner =
    case scanner of
        BarcodeScanner.Idle ->
            []

        BarcodeScanner.Failed message ->
            [ Feedback.errorBanner env.theme message ]

        BarcodeScanner.Starting ->
            [ Camera.preview env.theme (I18n.t env.language TidFoodSearchStartingCamera) ]

        BarcodeScanner.Scanning ->
            [ Camera.preview env.theme (I18n.t env.language TidFoodSearchCenterBarcode) ]


onEnterSubmit : msg -> Element.Attribute msg
onEnterSubmit submitMsg =
    Element.htmlAttribute
        (Html.Events.preventDefaultOn "keydown"
            (Decode.field "key" Decode.string
                |> Decode.andThen
                    (\key ->
                        if key == "Enter" then
                            Decode.succeed ( submitMsg, True )

                        else
                            Decode.fail "not handled"
                    )
            )
        )


scopeControl : Env -> SearchScope -> Element (Action SearchEvent)
scopeControl env selectedScope =
    Element.row
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space4
        , Element.padding DesignTokens.space4
        , Background.color env.theme.inset
        , Border.width 1
        , Border.color env.theme.divider
        , Border.rounded DesignTokens.radiusControl
        ]
        (List.map (scopeSegment env selectedScope) searchScopes)


scopeSegment : Env -> SearchScope -> SearchScope -> Element (Action SearchEvent)
scopeSegment env selectedScope scope =
    let
        selected : Bool
        selected =
            scope == selectedScope

        foreground : Element.Color
        foreground =
            if selected then
                env.theme.accentInk

            else
                env.theme.text2

        background : Element.Color
        background =
            if selected then
                env.theme.accentSoft

            else
                env.theme.inset
    in
    Input.button
        [ Element.width (Element.fillPortion 1)
        , Element.height (Element.px DesignTokens.minimumTargetSize)
        , Background.color background
        , Border.rounded DesignTokens.radiusControl
        , Font.color foreground
        , Font.medium
        , Typography.caption
        , Element.htmlAttribute
            (Html.Attributes.attribute "aria-pressed"
                (if selected then
                    "true"

                 else
                    "false"
                )
            )
        , UiCommon.uiClass "ui-motion ui-pressable"
        , if selected then
            Element.mouseOver []

          else
            Element.mouseOver [ Background.color env.theme.accentSoft ]
        ]
        { onPress = Just (Send (SearchEvent.Scope scope))
        , label =
            Element.el
                [ Element.centerX
                , Element.centerY
                , Element.clip
                , UiCommon.uiClass "ui-text-ellipsis"
                ]
                (Element.text (scopeLabel env.language scope))
        }


searchScopes : List SearchScope
searchScopes =
    [ SearchScope.All, SearchScope.History, SearchScope.MyFoods, SearchScope.Barcode ]


scopeLabel : Language -> SearchScope -> String
scopeLabel language scope =
    case scope of
        SearchScope.All ->
            I18n.t language TidFoodSearchScopeAll

        SearchScope.History ->
            I18n.t language TidFoodSearchScopeHistory

        SearchScope.MyFoods ->
            I18n.t language TidFoodSearchScopeCustom

        SearchScope.MyMeals ->
            I18n.t language TidTitleMyMeals

        SearchScope.Barcode ->
            I18n.t language TidFoodSearchScopeBarcode


bodyView : Env -> SearchView -> Element (Action SearchEvent)
bodyView env page =
    case page.body of
        SearchBody.Recents recents ->
            recentsView env page.addError recents

        SearchBody.Results results ->
            resultsView env page results

        SearchBody.Barcode barcode ->
            barcodeBodyView env barcode


resultsView :
    Env
    -> SearchView
    ->
        { results
            | status : Status
            , rows : List ResultView
            , hasMore : Bool
            , loadingMore : Bool
            , moreError : Maybe String
        }
    -> Element (Action SearchEvent)
resultsView env page results =
    let
        -- A meal can only be previewed on its page here, not logged from it.
        foods : List ResultView
        foods =
            List.filter (not << .isMeal) results.rows
    in
    case results.status of
        Status.Loading ->
            resultsSectionSkeleton env

        Status.Failed problem ->
            Problem.retry env problem

        Status.Ready ->
            if List.isEmpty foods && not results.hasMore then
                textEmptyState env page.scope

            else
                Element.el [ Element.width Element.fill, UiCommon.testId "search-results" ]
                    (Surface.section env.theme
                        { header =
                            Just
                                (Typography.subsectionTitle env.theme
                                    (I18n.t env.language TidFoodSearchResults)
                                )
                        , body =
                            List.map
                                (\item ->
                                    SearchView.resultRow env
                                        { query = page.query
                                        , item = item
                                        , onSelect = Send (SearchEvent.OpenProduct item.id)
                                        }
                                )
                                foods
                                ++ Feedback.errorBanners env.theme results.moreError
                        , footer =
                            if results.hasMore then
                                Just (loadMoreButton env results.loadingMore)

                            else
                                Nothing
                        }
                    )


loadMoreButton : Env -> Bool -> Element (Action SearchEvent)
loadMoreButton env loading =
    Button.textButton env.device
        env.theme
        { tone = Button.Ghost
        , width = Button.FullWidth
        , label = I18n.t env.language TidFoodSearchShowMore
        , onPress = Send SearchEvent.LoadMore
        , submitState = Just (Button.submittingOrIdle loading)
        , submittingLabel = Just (I18n.t env.language TidCommonLoading)
        , trailing = Nothing
        }


textEmptyState : Env -> SearchScope -> Element msg
textEmptyState env scope =
    Feedback.emptyStateWithIcon env.theme
        { icon = Icon.SearchX
        , message =
            case scope of
                SearchScope.History ->
                    I18n.t env.language TidFoodSearchNoLoggedFoods

                SearchScope.MyFoods ->
                    I18n.t env.language TidFoodSearchNoCustomFoods

                _ ->
                    I18n.t env.language TidFoodSearchNoFoods
        }


barcodeBodyView :
    Env
    ->
        { barcode
            | code : String
            , scanner : BarcodeScanner
            , lookingUp : Bool
            , notFound : Bool
            , problem : Maybe Problem
        }
    -> Element (Action SearchEvent)
barcodeBodyView env barcode =
    if List.member barcode.scanner [ BarcodeScanner.Starting, BarcodeScanner.Scanning ] then
        Element.none

    else if barcode.lookingUp then
        barcodeSectionSkeleton env

    else if barcode.notFound then
        Feedback.emptyStateWithIcon env.theme
            { icon = Icon.SearchX, message = I18n.t env.language TidFoodSearchBarcodeNotFound }

    else
        case barcode.problem of
            Just problem ->
                Feedback.errorRetry env.theme
                    env.language
                    env.device
                    { message = problem.message
                    , pose = Problem.pose problem.pose
                    , title = problem.title
                    , onRetry = Send SearchEvent.LookUpBarcode
                    }

            Nothing ->
                if String.trim barcode.code == "" then
                    Feedback.emptyState env.theme
                        (I18n.t env.language TidFoodSearchEnterBarcodePrompt)

                else
                    Element.none


recentsView :
    Env
    -> Maybe String
    -> { recents | status : Status, rows : List RecentView }
    -> Element (Action SearchEvent)
recentsView env addError recents =
    Element.column
        [ Element.width Element.fill
        , Element.height Element.fill
        , Element.spacing DesignTokens.space8
        ]
        [ Feedback.maybeErrorBanner env.theme addError
        , case recents.status of
            Status.Loading ->
                recentsSectionSkeleton env

            Status.Failed problem ->
                Problem.retry env problem

            Status.Ready ->
                if List.isEmpty recents.rows then
                    Feedback.emptyStateWithIcon env.theme
                        { icon = Icon.Utensils
                        , message = I18n.t env.language TidFoodSearchNoRecents
                        }

                else
                    Element.el [ Element.width Element.fill, UiCommon.testId "search-recents" ]
                        (Surface.section env.theme
                            { header =
                                Just
                                    (Typography.sectionTitle env.theme
                                        (I18n.t env.language TidFoodSearchRecent)
                                    )
                            , body = List.map (recentItemRow env) recents.rows
                            , footer = Nothing
                            }
                        )
        ]


recentItemRow : Env -> RecentView -> Element (Action SearchEvent)
recentItemRow env item =
    Element.column
        [ Element.width Element.fill, UiCommon.testId "recent-item" ]
        [ Surface.listRow
            { onSelect = Send (openRecent item)
            , leading = [ Product.macroDotGhost ]
            , title = Typography.wrappedListItemTitle env.theme item.name
            , subtitle = [ Typography.mutedCaptionParagraph env.theme item.detail ]
            , trailing = []
            }

        -- Quick-add chips sit outside `Surface.listRow`, whose subtitle slot is
        -- inside the row-select button and cannot hold nested buttons.
        , Element.wrappedRow
            [ Element.width Element.fill
            , Element.spacing DesignTokens.space8
            , Element.paddingEach
                { top = 0
                , right = 0
                , bottom = DesignTokens.space16
                , left = 0
                }
            ]
            (List.map (quickAddChip env item) item.chips)
        ]


openRecent : RecentView -> SearchEvent
openRecent item =
    case item.mealId of
        Just id ->
            SearchEvent.OpenMeal id

        Nothing ->
            SearchEvent.OpenProduct (Maybe.withDefault "" item.productId)


quickAddChip : Env -> RecentView -> ChipView -> Element (Action SearchEvent)
quickAddChip env item chip =
    let
        ( tone, submitState, submittingLabel ) =
            case chip.state of
                ChipState.Ready ->
                    ( Button.Soft, Nothing, Nothing )

                ChipState.Adding ->
                    ( Button.Soft
                    , Just Button.Submitting
                    , Just (I18n.t env.language TidFoodSearchAdding)
                    )

                ChipState.Added ->
                    ( Button.Primary, Just Button.Submitted, Nothing )

                ChipState.Blocked ->
                    ( Button.Soft, Just Button.Disabled, Nothing )
    in
    Button.textButton env.device
        env.theme
        { tone = tone
        , width = Button.ContentWidth
        , label = "+ " ++ chip.label
        , onPress = Send (SearchEvent.QuickAdd { key = item.key, quantity = chip.quantity })
        , submitState = submitState
        , submittingLabel = submittingLabel
        , trailing = Nothing
        }


adHocLogView : Env -> Element (Action SearchEvent)
adHocLogView env =
    Surface.formSection env.theme
        (I18n.t env.language TidFoodSearchAdHocTitle)
        [ Typography.mutedParagraph env.theme (I18n.t env.language TidFoodSearchAdHocDescription)
        , Button.textButton env.device
            env.theme
            { tone = Button.Ghost
            , width = Button.FullWidth
            , label = I18n.t env.language TidFoodSearchEnterManually
            , onPress = Send SearchEvent.CreateAdHoc
            , submitState = Just Button.Idle
            , submittingLabel = Just (I18n.t env.language TidFoodSearchEnterManually)
            , trailing = Nothing
            }
        ]


resultsSectionSkeleton : Env -> Element msg
resultsSectionSkeleton env =
    Element.el
        [ Element.width Element.fill, UiCommon.testId "search-results" ]
        (Surface.section env.theme
            { header =
                Just
                    (Skeleton.elLine env.theme
                        { size = Typography.sizeCardTitle, width = Element.px 120 }
                    )
            , body = List.repeat 3 (resultRowSkeleton env.theme)
            , footer = Nothing
            }
        )


resultRowSkeleton : Theme -> Element msg
resultRowSkeleton theme =
    Skeleton.row
        { leading = [ Skeleton.dot theme ]
        , title =
            Skeleton.elLine theme
                { size = Skeleton.lineBox Typography.sizeBody
                , width = Element.fill
                }
        , subtitle =
            [ Skeleton.elLine theme
                { size = Skeleton.lineBox Typography.sizeBody, width = Element.fillPortion 2 }
            ]
        , trailing = []
        }


recentsSectionSkeleton : Env -> Element msg
recentsSectionSkeleton env =
    Element.column
        [ Element.width Element.fill
        , Element.height Element.fill
        , Element.spacing DesignTokens.space8
        ]
        [ Element.el
            [ Element.width Element.fill, UiCommon.testId "search-recents" ]
            (Surface.section env.theme
                { header =
                    Just
                        (Skeleton.elLine env.theme
                            { size = Typography.sizeSectionTitle, width = Element.px 120 }
                        )
                , body = List.repeat 3 (recentRowSkeleton env.theme)
                , footer = Nothing
                }
            )
        ]


{-| A recent item row plus its quick-add chip row. The loaded row is a 47px
list row with a 13px caption line (14px line box), followed by a 52px chip block
(44px buttons with 4px padding). The empty leading element reserves the slot the
loaded `macroDotGhost` fills.
-}
recentRowSkeleton : Theme -> Element msg
recentRowSkeleton theme =
    Element.column
        [ Element.width Element.fill, UiCommon.testId "recent-item" ]
        [ Skeleton.row
            { leading = [ Element.none ]
            , title =
                Skeleton.elLine theme
                    { size = Skeleton.lineBox Typography.sizeBody
                    , width = Element.fill
                    }
            , subtitle =
                [ Skeleton.elLine theme
                    { size = Skeleton.lineBox Typography.sizeCaption
                    , width = Element.fillPortion 2
                    }
                ]
            , trailing = []
            }
        , Element.wrappedRow
            [ Element.width Element.fill
            , Element.spacing DesignTokens.space8
            , Element.padding DesignTokens.space4
            ]
            (List.repeat 2 (quickAddChipSkeleton theme))
        ]


quickAddChipSkeleton : Theme -> Element msg
quickAddChipSkeleton theme =
    Element.el
        [ Element.width (Element.px 80)
        , Element.height (Element.px 44)
        , Background.color theme.inset
        , Border.rounded DesignTokens.radiusPill
        , UiCommon.skeletonRegion
        ]
        Element.none


barcodeSectionSkeleton : Env -> Element msg
barcodeSectionSkeleton env =
    Element.el
        [ Element.width Element.fill, UiCommon.testId "barcode-result" ]
        (Surface.section env.theme
            { header =
                Just
                    (Skeleton.elLine env.theme
                        { size = Typography.sizeCardTitle, width = Element.px 120 }
                    )
            , body = List.repeat 2 (resultRowSkeleton env.theme)
            , footer = Nothing
            }
        )
